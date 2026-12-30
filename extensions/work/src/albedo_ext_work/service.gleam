import albedo_ext_work/ledger as work
import albedo_ext_work/notifications
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import albedo_wire.{type Patch, Clear, Keep, Set}
import albedo_wire/common
import albedo_wire/work as wire
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri
import mist

fn failure(error: work.Error) -> api.Failure {
  case error {
    work.Invalid("remove its sub-items first" as detail) ->
      api.Failure(409, "has_children", detail)
    work.Invalid(detail) -> api.invalid(detail)
    work.NotFound -> api.Failure(404, "not_found", "work item not found")
    work.Conflict ->
      api.Failure(412, "precondition_failed", "work item changed")
    work.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

pub fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("work", fn(daemon, req, route, matched) {
    case route {
      router.ListWork -> list_items(daemon, matched)
      router.CreateWork -> create_item(daemon, matched)
      router.GetWork(id) -> get_item(daemon, id, matched)
      router.PatchWork(id) -> patch_item(daemon, id, req, matched)
      router.DeleteWork(id) -> delete_item(daemon, id, req, matched)
      _ -> Error(api.not_found())
    }
  })
}

fn list_items(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_list_work_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  let binding = "work:" <> workspace
  use after <- result.try(
    api.page_start(daemon.home, binding, query.next, api.resource_id(_, "work")),
  )
  use items <- result.try(
    work.list(daemon.storage, daemon.origins, workspace, after, query.limit)
    |> result.map_error(failure),
  )
  let #(resources, encoded, next) =
    api.resource_page(
      items,
      query.limit,
      daemon.home,
      binding,
      resource(_, workspace),
      wire.encode_work_resource,
      fn(item) { item.value.id },
    )
  use client_page <- result.try(
    descriptor(encoded, workspace)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  Ok(api.reply(
    200,
    wire.encode_work_page(wire.WorkPage(
      items: resources,
      next:,
      page: Some(client_page),
      glance: None,
    )),
  ))
}

fn create_item(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_create_work_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.work_create_decoder(),
  ))
  let session = option.flatten(fields.session_id)
  use parent <- result.try(case option.flatten(fields.parent_id) {
    None -> Ok(None)
    Some(id) -> api.resource_id(id, "work") |> result.map(Some)
  })
  use item <- result.try(
    work.create_assigned(
      daemon.storage,
      daemon.origins,
      workspace,
      fields.title,
      option.unwrap(fields.notes, ""),
      parent,
      session,
      option.flatten(fields.run_id),
    )
    |> result.map_error(failure),
  )
  let target = option.or(option.flatten(fields.notify_session_id), session)
  Ok(api.created(
    url(item.id, workspace),
    change(daemon, item, workspace, notify(daemon, target, item, "added")),
  ))
}

fn get_item(
  daemon: extension.Daemon,
  id: String,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_get_work_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use id <- result.try(api.resource_id(id, "work"))
  use item <- result.try(
    work.get(daemon.storage, daemon.origins, workspace, id)
    |> result.map_error(failure),
  )
  Ok(api.reply_with_etag(200, etag(item), wire.encode_work_item(value(item))))
}

fn patch_item(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_patch_work_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use id <- result.try(api.resource_id(id, "work"))
  use current <- result.try(
    work.get(daemon.storage, daemon.origins, workspace, id)
    |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_work_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.work_patch_decoder(),
  ))
  let primary = work.primary(current)
  use session <- result.try(patched_identity(fields.session_id, primary))
  let sessions = case session {
    _ if session == primary -> current.sessions
    Some(id) -> [id]
    None -> []
  }
  let assigned = work.assign(current, sessions, fields.run_id)
  use _ <- result.try(identity(assigned.run))
  use changed <- result.try(
    work.update(
      daemon.storage,
      daemon.origins,
      workspace,
      work.Item(
        ..assigned,
        title: option.unwrap(fields.title, current.title),
        notes: option.unwrap(fields.notes, current.notes),
        status: option.unwrap(fields.status, current.status),
      ),
    )
    |> result.map_error(failure),
  )
  let target = case fields.notify_session_id {
    Keep | Clear -> work.primary(changed)
    Set(id) -> Some(id)
  }
  Ok(api.reply(
    200,
    change(
      daemon,
      changed,
      workspace,
      notify(daemon, target, changed, "changed"),
    ),
  ))
}

fn patched_identity(
  field: Patch(String),
  current: Option(String),
) -> Result(Option(String), api.Failure) {
  case field {
    // Older rows can contain IDs that never passed through the HTTP decoder.
    Keep -> identity(current)
    Clear -> Ok(None)
    Set(value) -> Ok(Some(value))
  }
}

fn identity(value: Option(String)) -> Result(Option(String), api.Failure) {
  case value {
    None -> Ok(None)
    Some(id) ->
      decode.run(dynamic.string(id), common.id_decoder())
      |> result.map(Some)
      |> result.replace_error(api.invalid("invalid session or run identity"))
  }
}

fn delete_item(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_delete_work_query,
  ))
  use workspace <- result.try(api.workspace_key(query.workspace))
  use id <- result.try(api.resource_id(id, "work"))
  use current <- result.try(
    work.get(daemon.storage, daemon.origins, workspace, id)
    |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_delete_work_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use deleted <- result.try(
    work.delete(daemon.storage, daemon.origins, workspace, id, current.revision)
    |> result.map_error(failure),
  )
  daemon.invalidate(item_urls(id, workspace), [], True)
  let target = option.or(query.notify_session_id, work.primary(deleted))
  Ok(api.deletion(int.to_string(id), notify(daemon, target, deleted, "removed")))
}

fn url(id: Int, workspace: String) -> String {
  router.path(router.GetWork(int.to_string(id)))
  <> "?workspace="
  <> uri.percent_encode(workspace)
}

pub fn item_urls(id: Int, workspace: String) -> List(String) {
  [url(id, workspace), resource_url("", workspace)]
}

fn etag(item: work.Item) -> String {
  api.revision_etag("work", item.id, item.revision)
}

fn value(item: work.Item) -> wire.WorkItem {
  wire.WorkItem(
    id: int.to_string(item.id),
    workspace: item.workspace,
    title: item.title,
    notes: item.notes,
    parent_id: option.map(item.parent, int.to_string),
    session_id: work.primary(item),
    session_ids: item.sessions,
    run_id: item.run,
    status: item.status,
    revision: int.to_string(item.revision),
    created_at: item.created_at,
    updated_at: item.updated_at,
  )
}

fn resource(item: work.Item, workspace: String) -> wire.WorkResource {
  wire.WorkResource(url(item.id, workspace), etag(item), value(item))
}

fn change(
  daemon: extension.Daemon,
  item: work.Item,
  workspace: String,
  notification: api.Notification,
) -> json.Json {
  daemon.invalidate(item_urls(item.id, workspace), [], True)
  wire.encode_work_change(wire.WorkChange(
    resource: resource(item, workspace),
    notification: api.wire_notification(notification),
  ))
}

fn notify(
  daemon: extension.Daemon,
  target: Option(String),
  item: work.Item,
  verb: String,
) -> api.Notification {
  case target {
    None -> api.NotRequested
    Some(session) ->
      case
        notifications.queue(daemon.storage, daemon.inbox, session, item, verb)
      {
        Ok(_) -> api.Queued
        Error(_) -> api.Failed("the session could not accept the work note")
      }
  }
}

fn descriptor(
  encoded: List(#(work.Item, json.Json)),
  workspace: String,
) -> Result(common.PageDescriptor, String) {
  let items = list.map(encoded, fn(item) { item.0 })
  use declared_actions <- result.try(client_api.actions(actions(workspace)))
  Ok(client_api.page(
    title: "work",
    summary: int.to_string(list.length(items)) <> " items",
    empty_state: "nothing tracked yet",
    glance: Some(glance(items, workspace)),
    actions: declared_actions,
    rows: list.map(encoded, fn(entry) {
      let item = entry.0
      common.PageRow(
        id: int.to_string(item.id),
        text: item.title,
        badge: Some(wire.work_item_status_to_string(item.status)),
        tone: common.PageRowTonePlain,
        detail: Some(api.content_preview(item.notes, 4000)),
        resource: entry.1,
      )
    }),
  ))
}

fn actions(workspace: String) -> List(client_api.Action) {
  let statuses =
    list.map(
      [
        wire.WorkItemStatusOpen,
        wire.WorkItemStatusActive,
        wire.WorkItemStatusBlocked,
        wire.WorkItemStatusDone,
        wire.WorkItemStatusCancelled,
      ],
      wire.work_item_status_to_string,
    )
  let query = [
    #("workspace", common.BindingLiteral(common.encode_workspace(workspace))),
  ]
  let path = [#("item_id", common.BindingRow("/resource/value/id"))]
  let headers = [#("If-Match", common.BindingRow("/resource/etag"))]
  let patch =
    client_api.Operation(
      ..client_api.operation(ops.op_patch_work),
      path:,
      query:,
      headers:,
    )
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: [
        client_api.text_field("title", True),
        client_api.text_field("notes", False),
        client_api.text_field("parent_id", False),
      ],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_create_work),
        query:,
        body: [
          #("/session_id", common.BindingSession("/id")),
          ..client_api.form_body(["title", "notes", "parent_id"])
        ],
      ),
    ),
    client_api.Action(
      id: "edit",
      label: "edit",
      keyboard_hint: "ctrl+e",
      confirmation: None,
      fields: [
        common.FormField(
          ..client_api.text_field("title", False),
          default_binding: Some(client_api.row_default("/resource/value/title")),
        ),
        common.FormField(
          ..client_api.text_field("notes", False),
          default_binding: Some(client_api.row_default("/resource/value/notes")),
        ),
        common.FormField(
          ..client_api.choice_field("status", False, statuses),
          default_binding: Some(client_api.row_default("/resource/value/status")),
        ),
      ],
      operation: client_api.Operation(..patch, body: [
        #("/notify_session_id", common.BindingSession("/id")),
        ..client_api.form_body(["title", "notes", "status"])
      ]),
    ),
    client_api.Action(
      id: "done",
      label: "done",
      keyboard_hint: "ctrl+g",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(..patch, body: [
        #(
          "/status",
          common.BindingLiteral(wire.encode_work_item_status(
            wire.WorkItemStatusDone,
          )),
        ),
        #("/notify_session_id", common.BindingSession("/id")),
      ]),
    ),
    client_api.Action(
      id: "delete",
      label: "remove",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Remove this work item?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_delete_work),
        path:,
        query: [#("notify_session_id", common.BindingSession("/id")), ..query],
        headers:,
      ),
    ),
  ]
}

fn glance(items: List(work.Item), workspace: String) -> common.Glance {
  let rows =
    items
    |> list.filter(fn(item) {
      item.status != wire.WorkItemStatusDone
      && item.status != wire.WorkItemStatusCancelled
    })
    |> list.take(12)
    |> list.map(fn(item) {
      common.PageRow(
        id: int.to_string(item.id),
        text: api.content_preview(item.title, 64),
        badge: Some(wire.work_item_status_to_string(item.status)),
        tone: common.PageRowTonePlain,
        detail: None,
        resource: json.null(),
      )
    })
  common.Glance(
    extension: "work",
    title: "pending work",
    url: resource_url("", workspace),
    rows: rows,
    data: None,
  )
}

/// Native composition uses this typed bounded read without executing a command.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use items <- result.try(
    work.active(sidebar.storage, sidebar.origins, sidebar.workspace)
    |> result.map_error(fn(error) { failure(error).detail }),
  )
  Ok(page.Glance(
    "active work",
    list.map(items, fn(item) {
      page.Row(
        int.to_string(item.id),
        api.content_preview(item.title, 64),
        wire.work_item_status_to_string(item.status),
        page.Active,
        "",
      )
    }),
  ))
}

/// Canonical resource addressed by this extension sidebar.
pub fn resource_url(_session: String, workspace: String) -> String {
  router.path(router.ListWork) <> "?workspace=" <> uri.percent_encode(workspace)
}
