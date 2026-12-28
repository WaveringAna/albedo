import albedo_ext_paperclips/ledger
import albedo_ext_paperclips/notifications
import albedo_ext_paperclips/presentation
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_wire/common
import albedo_wire/paperclips as wire
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/dict
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import mist

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> api.Failure(404, "not_found", "paperclip not found")
    ledger.Conflict ->
      api.Failure(412, "precondition_failed", "paperclip changed")
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

pub fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("paperclips", fn(daemon, req, route, matched) {
    case route {
      router.ListPaperclips -> list_items(daemon, matched)
      router.CreatePaperclips -> create_item(daemon, matched)
      router.GetPaperclips(id) -> get_item(daemon, id)
      router.PatchPaperclips(id) -> patch_item(daemon, id, req, matched)
      router.DeletePaperclips(id) -> delete_item(daemon, id, req)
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
    params.decode_list_paperclips_query,
  ))
  use before <- result.try(
    api.page_start(daemon.home, "paperclips", query.next, api.resource_id(
      _,
      "paperclip",
    )),
  )
  use items <- result.try(
    ledger.page(daemon.storage, before, query.limit)
    |> result.map_error(failure),
  )
  use labels <- result.try(
    ledger.session_labels(
      daemon.storage,
      items
        |> list.flat_map(fn(item) {
          option.values([item.session, item.resolved_by])
        })
        |> list.unique,
    )
    |> result.map_error(failure),
  )
  let #(resources, encoded, next) =
    api.resource_page(
      items,
      query.limit,
      daemon.home,
      "paperclips",
      resource,
      wire.encode_paperclip_resource,
      fn(item) { item.value.id },
    )
  use client_page <- result.try(
    descriptor(encoded, labels)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  Ok(api.reply(
    200,
    wire.encode_paperclip_page(wire.PaperclipPage(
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
  use fields <- result.try(api.matched_schema(
    matched,
    wire.paperclip_create_decoder(),
  ))
  use item <- result.try(
    ledger.create(
      daemon.storage,
      option.unwrap(option.flatten(fields.workspace), ""),
      option.unwrap(fields.topic, wire.PaperclipTopicOther),
      option.unwrap(fields.title, ""),
      fields.message,
      option.unwrap(fields.suggestion, ""),
      option.flatten(fields.session_id),
    )
    |> result.map_error(failure),
  )
  Ok(api.created(url(item.id), change(daemon, item, api.NotRequested)))
}

fn get_item(
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "paperclip"))
  use item <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  Ok(api.reply_with_etag(200, etag(item), wire.encode_paperclip(value(item))))
}

fn patch_item(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "paperclip"))
  use current <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_paperclips_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.paperclip_patch_decoder(),
  ))
  use status <- result.try(case fields.status, fields.reply {
    Some(wire.PaperclipPatchStatusResolved), None ->
      Ok(wire.PaperclipStatusResolved)
    Some(wire.PaperclipPatchStatusDismissed), None ->
      Ok(wire.PaperclipStatusDismissed)
    Some(wire.PaperclipPatchStatusAcknowledged), _ | None, Some(_) ->
      Ok(wire.PaperclipStatusAcknowledged)
    None, None -> Ok(current.status)
    _, _ ->
      Error(api.invalid("reply cannot accompany resolved or dismissed status"))
  })
  use changed <- result.try(
    ledger.patch(
      daemon.storage,
      ledger.Vent(
        ..current,
        status:,
        reply: option.unwrap(fields.reply, current.reply),
        resolution: option.unwrap(fields.resolution, current.resolution),
      ),
    )
    |> result.map_error(failure),
  )
  let notification = case fields.reply, current.session {
    None, _ -> api.NotRequested
    Some(reply), Some(_) ->
      case notifications.reply(daemon.storage, daemon.inbox, current, reply) {
        Ok(_) -> api.Queued
        Error(_) -> api.Failed("the session could not accept the reply")
      }
    Some(_), None -> api.Failed("the paperclip records no session to answer")
  }
  Ok(api.reply(200, change(daemon, changed, notification)))
}

fn delete_item(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "paperclip"))
  use current <- result.try(
    ledger.get(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_delete_paperclips_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use _ <- result.try(
    ledger.delete_observed(daemon.storage, id, current.revision)
    |> result.map_error(failure),
  )
  daemon.invalidate(item_urls(id), [], True)
  Ok(api.deletion(int.to_string(id), api.NotRequested))
}

fn url(id: Int) -> String {
  router.path(router.GetPaperclips(int.to_string(id)))
}

pub fn item_urls(id: Int) -> List(String) {
  [url(id), router.path(router.ListPaperclips)]
}

fn etag(item: ledger.Vent) -> String {
  api.revision_etag("paperclip", item.id, item.revision)
}

fn value(item: ledger.Vent) -> wire.Paperclip {
  wire.Paperclip(
    id: int.to_string(item.id),
    topic: item.topic,
    title: case item.title {
      "" -> api.content_preview(presentation.title(item), 1000)
      title -> title
    },
    message: item.message,
    suggestion: item.suggestion,
    reply: item.reply,
    status: item.status,
    session_id: item.session,
    workspace: case item.cwd {
      "" -> None
      cwd -> Some(cwd)
    },
    created_at: item.created_at,
    updated_at: item.updated_at,
    resolution: item.resolution,
    resolving_session_id: item.resolved_by,
    revision: int.to_string(item.revision),
  )
}

fn resource(item: ledger.Vent) -> wire.PaperclipResource {
  wire.PaperclipResource(url(item.id), etag(item), value(item))
}

fn change(
  daemon: extension.Daemon,
  item: ledger.Vent,
  notification: api.Notification,
) -> json.Json {
  daemon.invalidate(item_urls(item.id), [], True)
  wire.encode_paperclip_change(wire.PaperclipChange(
    resource: resource(item),
    notification: api.wire_notification(notification),
  ))
}

fn descriptor(
  encoded: List(#(ledger.Vent, json.Json)),
  labels: dict.Dict(String, String),
) -> Result(common.PageDescriptor, String) {
  let items = list.map(encoded, fn(item) { item.0 })
  use declared_actions <- result.try(client_api.actions(actions()))
  Ok(client_api.page(
    title: "paperclips",
    summary: int.to_string(list.length(items)) <> " items",
    empty_state: "no paperclips",
    glance: Some(glance(items)),
    actions: declared_actions,
    rows: list.map(encoded, fn(entry) {
      let item = entry.0
      common.PageRow(
        id: int.to_string(item.id),
        text: api.content_preview(
          case item.title {
            "" -> item.message
            title -> title
          },
          1000,
        ),
        badge: Some(wire.paperclip_status_to_string(item.status)),
        tone: common.PageRowTonePlain,
        detail: Some(api.content_preview(
          presentation.detail(labels, item),
          4000,
        )),
        resource: entry.1,
      )
    }),
  ))
}

fn actions() -> List(client_api.Action) {
  let topics =
    list.map(
      [
        wire.PaperclipTopicHarness,
        wire.PaperclipTopicWorkflow,
        wire.PaperclipTopicBug,
        wire.PaperclipTopicUser,
        wire.PaperclipTopicOther,
      ],
      wire.paperclip_topic_to_string,
    )
  let status = fn(value) {
    #(
      "/status",
      common.BindingLiteral(wire.encode_paperclip_patch_status(value)),
    )
  }
  let path = [#("item_id", common.BindingRow("/resource/value/id"))]
  let headers = [#("If-Match", common.BindingRow("/resource/etag"))]
  let patch =
    client_api.Operation(
      ..client_api.operation(ops.op_patch_paperclips),
      path:,
      headers:,
    )
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: [
        client_api.choice_field("topic", False, topics),
        client_api.text_field("title", False),
        client_api.text_field("message", True),
        client_api.text_field("suggestion", False),
      ],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_create_paperclips),
        body: client_api.form_body(["topic", "title", "message", "suggestion"]),
      ),
    ),
    client_api.Action(
      id: "reply",
      label: "reply",
      keyboard_hint: "ctrl+t",
      confirmation: None,
      fields: [
        common.FormField(
          ..client_api.text_field("reply", True),
          default_binding: Some(client_api.row_default("/resource/value/reply")),
        ),
      ],
      operation: client_api.Operation(
        ..patch,
        body: client_api.form_body(["reply"]),
      ),
    ),
    client_api.Action(
      id: "acknowledge",
      label: "acknowledge",
      keyboard_hint: "ctrl+g",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(..patch, body: [
        status(wire.PaperclipPatchStatusAcknowledged),
      ]),
    ),
    client_api.Action(
      id: "resolve",
      label: "resolve",
      keyboard_hint: "ctrl+y",
      confirmation: None,
      fields: [
        common.FormField(
          ..client_api.text_field("resolution", False),
          default_binding: Some(client_api.row_default(
            "/resource/value/resolution",
          )),
        ),
      ],
      operation: client_api.Operation(..patch, body: [
        status(wire.PaperclipPatchStatusResolved),
        ..client_api.form_body(["resolution"])
      ]),
    ),
    client_api.Action(
      id: "dismiss",
      label: "dismiss",
      keyboard_hint: "ctrl+x",
      confirmation: None,
      fields: [],
      operation: client_api.Operation(..patch, body: [
        status(wire.PaperclipPatchStatusDismissed),
      ]),
    ),
    client_api.Action(
      id: "delete",
      label: "delete",
      keyboard_hint: "ctrl+d",
      confirmation: Some("Delete this paperclip?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_delete_paperclips),
        path:,
        headers:,
      ),
    ),
  ]
}

fn glance(items: List(ledger.Vent)) -> common.Glance {
  let rows =
    items
    |> list.filter(fn(item) { item.status == wire.PaperclipStatusOpen })
    |> list.take(12)
    |> list.map(fn(item) {
      common.PageRow(
        id: int.to_string(item.id),
        text: api.content_preview(
          case item.title {
            "" -> item.message
            title -> title
          },
          64,
        ),
        badge: Some(wire.paperclip_status_to_string(item.status)),
        tone: common.PageRowTonePlain,
        detail: None,
        resource: json.null(),
      )
    })
  common.Glance(
    extension: "paperclips",
    title: "paperclips",
    url: router.path(router.ListPaperclips),
    rows: rows,
    data: None,
  )
}
