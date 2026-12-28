import albedo_clock
import albedo_ext_schedule/generated/sql/ledger_sql
import albedo_ext_schedule/ledger
import albedo_sdk/client_api
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import albedo_wire.{Clear, Keep, Set}
import albedo_wire/common
import albedo_wire/schedule as wire
import albedo_wire_operations as ops
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/uri
import mist

fn failure(error: ledger.Error) -> api.Failure {
  let message = ledger.error_text(error)
  case error {
    ledger.NotFound | ledger.SessionNotFound ->
      api.Failure(404, "not_found", message)
    ledger.Changed -> api.Failure(412, "precondition_failed", message)
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

pub fn routes() -> api.Routes(extension.Daemon) {
  api.Routes("schedule", fn(daemon, req, route, matched) {
    case route {
      router.ListSchedule -> list_jobs(daemon, matched)
      router.CreateSchedule -> create_job(daemon, matched)
      router.GetSchedule(id) -> get_job(daemon, id)
      router.PatchSchedule(id) -> patch_job(daemon, id, req, matched)
      router.DeleteSchedule(id) -> delete_job(daemon, id, req)
      _ -> Error(api.not_found())
    }
  })
}

fn list_jobs(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(api.decode_query(
    matched,
    params.decode_list_schedule_query,
  ))
  let session = query.session_id
  let binding = "schedule:" <> session
  use after <- result.try(
    api.page_start(daemon.home, binding, query.next, api.resource_id(
      _,
      "schedule",
    )),
  )
  use items <- result.try(
    ledger.page(daemon.storage, session, after, query.limit)
    |> result.map_error(fn(message) { failure(ledger.Storage(message)) }),
  )
  use resources <- result.try(list.try_map(items, resource))
  let #(items, encoded, next) =
    api.resource_page(
      resources,
      query.limit,
      daemon.home,
      binding,
      fn(item) { item },
      wire.encode_schedule_resource,
      fn(item) { item.value.id },
    )
  use client_page <- result.try(
    descriptor(encoded, session)
    |> result.map_error(api.Failure(500, "invalid_client_declaration", _)),
  )
  Ok(api.reply(
    200,
    wire.encode_schedule_page(wire.SchedulePage(
      items:,
      next:,
      page: Some(client_page),
      glance: None,
    )),
  ))
}

fn create_job(
  daemon: extension.Daemon,
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use fields <- result.try(api.matched_schema(
    matched,
    wire.schedule_create_decoder(),
  ))
  use item <- result.try(
    ledger.save(
      daemon.storage,
      fields.session_id,
      None,
      wire.schedule_job_kind_to_string(fields.kind),
      fields.prompt,
      option.unwrap(option.flatten(fields.delay_seconds), 0),
      option.flatten(fields.every_seconds),
    )
    |> result.map_error(failure),
  )
  use body <- result.map(change(daemon, item))
  api.created(url(item.id), body)
}

fn get_job(
  daemon: extension.Daemon,
  id: String,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "schedule"))
  use item <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  use value <- result.map(value(item))
  api.reply_with_etag(200, etag(item), wire.encode_schedule_job(value))
}

fn patch_job(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
  matched: api.Matched,
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "schedule"))
  use current <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_patch_schedule_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use fields <- result.try(api.matched_schema(
    matched,
    wire.schedule_patch_decoder(),
  ))
  let next_at = case fields.delay_seconds {
    Keep | Clear -> current.next_at
    Set(delay) -> albedo_clock.system_seconds() + delay
  }
  let every = case fields.every_seconds {
    Keep -> current.every
    Clear -> None
    Set(seconds) -> Some(seconds)
  }
  use changed <- result.try(
    ledger.update_observed(
      daemon.storage,
      ledger_sql.JobRow(
        ..current,
        kind: option.map(fields.kind, wire.schedule_job_kind_to_string)
          |> option.unwrap(current.kind),
        prompt: option.unwrap(fields.prompt, current.prompt),
        next_at:,
        every:,
      ),
    )
    |> result.map_error(failure),
  )
  change(daemon, changed) |> result.map(api.reply(200, _))
}

fn delete_job(
  daemon: extension.Daemon,
  id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use id <- result.try(api.resource_id(id, "schedule"))
  use current <- result.try(
    ledger.find(daemon.storage, id) |> result.map_error(failure),
  )
  use headers <- result.try(api.decode_headers(
    req,
    params.decode_delete_schedule_headers,
  ))
  use _ <- result.try(api.check_match(headers.if_match, etag(current)))
  use _ <- result.try(
    ledger.delete_observed(daemon.storage, id, current.revision)
    |> result.map_error(failure),
  )
  invalidate_job(daemon.invalidate, current.session, id)
  Ok(api.deletion(int.to_string(id), api.NotRequested))
}

fn url(id: Int) -> String {
  router.path(router.GetSchedule(int.to_string(id)))
}

pub fn invalidate_job(
  invalidate: fn(List(String), List(String), Bool) -> Nil,
  session: String,
  id: Int,
) -> Nil {
  invalidate([url(id), resource_url(session, "")], [session], False)
}

fn etag(item: ledger.Job) -> String {
  api.revision_etag("schedule", item.id, item.revision)
}

fn value(item: ledger.Job) -> Result(wire.ScheduleJob, api.Failure) {
  use kind <- result.map(
    wire.schedule_job_kind_from_string(item.kind)
    |> result.replace_error(
      failure(ledger.Storage("invalid stored schedule kind")),
    ),
  )
  wire.ScheduleJob(
    id: int.to_string(item.id),
    session_id: item.session,
    kind:,
    prompt: item.prompt,
    next_at: albedo_clock.format_rfc3339(item.next_at * 1000),
    every_seconds: item.every,
    revision: int.to_string(item.revision),
    created_at: item.created_at,
    updated_at: item.updated_at,
  )
}

fn resource(item: ledger.Job) -> Result(wire.ScheduleResource, api.Failure) {
  use value <- result.map(value(item))
  wire.ScheduleResource(url(item.id), etag(item), value)
}

fn change(
  daemon: extension.Daemon,
  item: ledger.Job,
) -> Result(json.Json, api.Failure) {
  invalidate_job(daemon.invalidate, item.session, item.id)
  use resource <- result.map(resource(item))
  wire.encode_schedule_change(wire.ScheduleChange(
    resource:,
    notification: api.wire_notification(api.NotRequested),
  ))
}

/// The session's next 12 jobs for the chat sidebar, soonest first, each led
/// by its timing: `in 4m`, `every 1h`, or `heartbeat 10m`.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use jobs <- result.try(ledger.list(sidebar.storage, sidebar.session, 12))
  let now = albedo_clock.system_seconds()
  Ok(page.Glance(
    "scheduled",
    list.map(jobs, fn(job) {
      let timing = case job.kind, job.every {
        "heartbeat", Some(every) -> "heartbeat " <> span(every)
        _, Some(every) -> "every " <> span(every)
        _, None -> "in " <> span(int.max(job.next_at - now, 0))
      }
      page.Row(
        int.to_string(job.id),
        timing <> " · " <> api.content_preview(job.prompt, 64),
        job.kind,
        page.Plain,
        "",
      )
    }),
  ))
}

/// Canonical resource addressed by this extension sidebar.
pub fn resource_url(session: String, _workspace: String) -> String {
  router.path(router.ListSchedule)
  <> "?session_id="
  <> uri.percent_encode(session)
}

/// Whole seconds in their largest whole unit, rounded down: 90 is `1m`.
fn span(seconds: Int) -> String {
  case seconds {
    _ if seconds >= 86_400 -> int.to_string(seconds / 86_400) <> "d"
    _ if seconds >= 3600 -> int.to_string(seconds / 3600) <> "h"
    _ if seconds >= 60 -> int.to_string(seconds / 60) <> "m"
    _ -> int.to_string(seconds) <> "s"
  }
}

fn descriptor(
  items: List(#(wire.ScheduleResource, json.Json)),
  session: String,
) -> Result(common.PageDescriptor, String) {
  use declared_actions <- result.try(client_api.actions(actions(session)))
  Ok(client_api.page(
    title: "schedule",
    summary: int.to_string(list.length(items)) <> " jobs",
    empty_state: "no scheduled prompts",
    glance: None,
    actions: declared_actions,
    rows: list.map(items, fn(entry) {
      let item = entry.0.value
      common.PageRow(
        id: item.id,
        text: api.content_preview(item.prompt, 1000),
        badge: Some(wire.schedule_job_kind_to_string(item.kind)),
        tone: common.PageRowTonePlain,
        detail: None,
        resource: entry.1,
      )
    }),
  ))
}

fn actions(session: String) -> List(client_api.Action) {
  let kinds =
    list.map(
      [
        wire.ScheduleJobKindOnce,
        wire.ScheduleJobKindRecurring,
        wire.ScheduleJobKindHeartbeat,
      ],
      wire.schedule_job_kind_to_string,
    )
  let fields = [
    client_api.choice_field("kind", True, kinds),
    client_api.text_field("prompt", True),
    client_api.integer_field("delay_seconds", False),
    client_api.integer_field("every_seconds", False),
  ]
  let body = client_api.form_body(list.map(fields, fn(field) { field.name }))
  let path = [#("job_id", common.BindingRow("/resource/value/id"))]
  let headers = [#("If-Match", common.BindingRow("/resource/etag"))]
  let patch =
    client_api.Operation(
      ..client_api.operation(ops.op_patch_schedule),
      path:,
      headers:,
    )
  [
    client_api.Action(
      id: "create",
      label: "add",
      keyboard_hint: "ctrl+o",
      confirmation: None,
      fields: fields,
      operation: client_api.Operation(
        ..client_api.operation(ops.op_create_schedule),
        body: [
          #("/session_id", common.BindingLiteral(common.encode_id(session))),
          ..body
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
          ..client_api.choice_field("kind", False, kinds),
          default_binding: Some(client_api.row_default("/resource/value/kind")),
        ),
        common.FormField(
          ..client_api.text_field("prompt", False),
          default_binding: Some(client_api.row_default("/resource/value/prompt")),
        ),
        client_api.integer_field("delay_seconds", False),
        common.FormField(
          ..client_api.integer_field("every_seconds", False),
          default_binding: Some(client_api.row_default(
            "/resource/value/every_seconds",
          )),
        ),
      ],
      operation: client_api.Operation(..patch, body:),
    ),
    client_api.Action(
      id: "once",
      label: "run once",
      keyboard_hint: "",
      confirmation: None,
      fields: [
        client_api.integer_field("delay_seconds", False),
      ],
      operation: client_api.Operation(..patch, body: [
        #(
          "/kind",
          common.BindingLiteral(wire.encode_schedule_job_kind(
            wire.ScheduleJobKindOnce,
          )),
        ),
        #("/every_seconds", common.BindingLiteral(json.null())),
        ..client_api.form_body(["delay_seconds"])
      ]),
    ),
    client_api.Action(
      id: "delete",
      label: "delete",
      keyboard_hint: "ctrl+x",
      confirmation: Some("Delete this scheduled prompt?"),
      fields: [],
      operation: client_api.Operation(
        ..client_api.operation(ops.op_delete_schedule),
        path:,
        headers:,
      ),
    ),
  ]
}
