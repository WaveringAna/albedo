//// The session's Honcho controls and their declarative slash-command page.

import albedo_clock
import albedo_ext_honcho/config
import albedo_ext_honcho/forks
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_ext_honcho/worker
import albedo_sdk/client_api as client
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/service
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import albedo_wire
import albedo_wire/common
import albedo_wire/honcho as wire
import albedo_wire_operations as ops
import albedo_wire_router as router
import gleam/bool
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/uri
import sqlight

const actions = [
  wire.ChangeHonchoSessionRequestActionBind,
  wire.ChangeHonchoSessionRequestActionBackfill,
  wire.ChangeHonchoSessionRequestActionClone,
  wire.ChangeHonchoSessionRequestActionCancelClone,
  wire.ChangeHonchoSessionRequestActionRetry,
  wire.ChangeHonchoSessionRequestActionResend,
]

pub fn commands() -> extension.Plugin {
  extension.CommandPlugin([
    command.resource(
      "/honcho",
      "Inspect or change this session's Honcho enrollment and delivery.",
    ),
  ])
}

/// The session resource the operator page reads, as clients key it.
fn session_url(session: String) -> String {
  router.path(router.ReadHonchoSession(uri.percent_encode(session)))
}

fn operation(op: ops.Operation, binding: common.Binding) -> client.Operation {
  client.Operation(..client.operation(op), path: [
    #("session_id", binding),
  ])
}

pub fn clients() -> extension.Plugin {
  let session = common.BindingSession("/id")
  extension.ClientPlugin([
    client.Command(
      "/honcho",
      client.Read,
      [],
      operation(ops.op_read_honcho_session, session),
    ),
    client.Command(
      "/honcho",
      client.Mutation,
      [
        client.choice_field(
          "action",
          True,
          list.map(actions, wire.change_honcho_session_request_action_to_string),
        ),
      ],
      client.Operation(
        ..operation(ops.op_change_honcho_session, session),
        body: [
          #("/action", common.BindingForm("/action")),
        ],
      ),
    ),
  ])
}

pub fn service(
  manager: worker.Manager,
  attachment: ledger.Lookup,
) -> extension.Started {
  extension.StartedService(
    service.json(4096, fn(daemon, parts, req) {
      use _ <- result.try(api.parameters(req, []))
      let selected = api.route("honcho", req.method, parts)
      // Preserve the session lookup before returning a method error.
      let target = case selected {
        Error(router.MethodNotAllowed(_)) ->
          api.route("honcho", http.Get, parts)
        _ -> selected
      }
      use session <- result.try(case target {
        Ok(router.ReadHonchoSession(id)) | Ok(router.ChangeHonchoSession(id)) ->
          Ok(id)
        _ -> Error(api.Failure(404, "not_found", "Unknown Honcho resource"))
      })
      use found <- result.try(
        sessions.find(daemon.storage, session)
        |> result.map_error(api.Failure(503, "storage_unavailable", _)),
      )
      use <- bool.guard(
        found == None,
        Error(api.Failure(404, "not_found", "Unknown session")),
      )
      let access = ledger.Access(daemon.storage, attachment)
      use _ <- result.try(case selected {
        Ok(router.ReadHonchoSession(_)) -> api.empty_body(req)
        Ok(router.ChangeHonchoSession(_)) -> {
          use action <- result.try(requested_change(req))
          use _ <- result.try(
            change(manager, access, session, action)
            |> result.map_error(api.Failure(409, "honcho_conflict", _)),
          )
          daemon.invalidate([session_url(session)], [session], False)
          Ok(Nil)
        }
        _ -> Ok(Nil)
      })
      case selected {
        Error(router.MethodNotAllowed(methods)) ->
          Ok(api.allow(methods, "Use GET or POST"))
        _ ->
          status(access, session)
          |> result.map(api.reply(200, _))
          |> result.map_error(api.Failure(503, "storage_unavailable", _))
      }
    }),
  )
}

/// The change a request names. Internal: public for the package tests.
@internal
pub fn requested_change(
  req: request.Request(BitArray),
) -> Result(wire.ChangeHonchoSessionRequestAction, api.Failure) {
  use raw <- result.try(api.json_body(req))
  case decode.run(raw, wire.change_honcho_session_request_decoder()) {
    Ok(body) -> Ok(body.action)
    Error(_) -> {
      // Only a well-formed request with an unknown action gets this code.
      let shape =
        albedo_wire.closed(
          ["action"],
          decode.field("action", decode.string, decode.success),
        )
      case decode.run(raw, shape) {
        Ok(_) ->
          Error(api.Failure(400, "invalid_action", "Unknown Honcho action"))
        Error(_) -> Error(api.invalid("request fields have invalid values"))
      }
    }
  }
}

fn change(
  manager: worker.Manager,
  access: ledger.Access,
  session: String,
  action: wire.ChangeHonchoSessionRequestAction,
) -> Result(Nil, String) {
  use _ <- result.try(case action {
    wire.ChangeHonchoSessionRequestActionBind -> {
      use o <- result.try(ledger.opening(access, session))
      ledger.bind(access, session, o, True)
    }
    wire.ChangeHonchoSessionRequestActionCancelClone -> {
      use conn, _, _ <- with_binding(access, session)
      forks.cancel(conn, session)
    }
    wire.ChangeHonchoSessionRequestActionClone ->
      with_binding(access, session, forks.request)
    wire.ChangeHonchoSessionRequestActionBackfill -> {
      use conn, _, _ <- with_binding(access, session)
      sql.backfill(conn, session)
    }
    wire.ChangeHonchoSessionRequestActionRetry -> {
      use conn, _, _ <- with_binding(access, session)
      sql.unblock(conn, session)
    }
    wire.ChangeHonchoSessionRequestActionResend -> {
      use conn, row, _ <- with_binding(access, session)
      use <- bool.guard(when: row.blocked == "", return: Ok(Nil))
      use pending <- result.try(
        sql.pending(conn, session) |> albedo_sqlite.optional_first,
      )
      use _ <- result.try(case pending {
        Some(entry) -> sql.attempt(conn, 0, session, entry.source_key)
        None -> Ok(Nil)
      })
      sql.unblock(conn, session)
    }
  })
  worker.send(manager, worker.Wake(session))
  Ok(Nil)
}

fn with_binding(
  access: ledger.Access,
  session: String,
  apply: fn(sqlight.Connection, sql.BindingRow, forks.Parent) ->
    Result(Nil, String),
) -> Result(Nil, String) {
  use dest <- result.try(config.owner_config())
  use conn, enabled <- ledger.with_default(access)
  use <- storage.transaction(conn)
  let current = ledger.current_in(access, enabled, conn, _, dest)
  use row <- result.try(current(session))
  apply(conn, row, current)
}

/// The session's enrollment and delivery state as data, for callers such as
/// the kernel binding that cannot show the operator page.
pub fn details(
  access: ledger.Access,
  session: String,
) -> Result(json.Json, String) {
  use #(status, _) <- result.map(snapshot(access, session))
  wire.encode_honcho_session_status(status)
}

fn snapshot(
  access: ledger.Access,
  session: String,
) -> Result(#(wire.HonchoSessionStatus, option.Option(sql.BindingRow)), String) {
  use inspection <- result.try(ledger.inspection(access, session))
  use conn <- storage.reading(access.storage)
  use fork <- result.try(
    sql.fork_status(conn, session) |> albedo_sqlite.optional_first,
  )
  use pending <- result.try(
    sql.count_pending(conn, session) |> albedo_sqlite.first("No pending count"),
  )
  use row <- result.try(
    sql.binding(conn, session) |> albedo_sqlite.optional_first,
  )
  let #(enrolled, paused) = case inspection {
    ledger.Active(binding) ->
      case binding.blocked {
        "" -> #(True, None)
        reason -> #(True, Some(reason))
      }
    ledger.Inactive(reason) -> #(False, Some(reason))
  }
  let status =
    wire.HonchoSessionStatus(
      enrolled:,
      pending:,
      fork_copy: fork,
      endpoint: option.map(row, fn(b) { b.endpoint }),
      human_peer: option.map(row, fn(b) { b.human }),
      assistant_peer: option.map(row, fn(b) { b.assistant }),
      next_attempt_ms: option.then(row, fn(b) { timestamp(b.next_attempt) }),
      workspace: option.map(row, fn(b) { b.workspace }),
      remote_session: option.map(row, fn(b) { b.remote }),
      last_delivery_ms: option.then(row, fn(b) { timestamp(b.last_delivery) }),
      paused:,
    )
  Ok(#(status, row))
}

fn timestamp(ms: Int) -> option.Option(Int) {
  case ms {
    0 -> None
    t -> Some(t)
  }
}

fn status(access: ledger.Access, session: String) -> Result(json.Json, String) {
  use #(details, row) <- result.try(snapshot(access, session))
  let binding = common.BindingLiteral(json.string(session))
  use controls <- result.map(
    client.actions(
      list.map(actions, fn(action) {
        let name = wire.change_honcho_session_request_action_to_string(action)
        let confirmation = case action {
          wire.ChangeHonchoSessionRequestActionResend ->
            Some(
              "Resend the pending message? Honcho may already have received it.",
            )
          wire.ChangeHonchoSessionRequestActionBackfill ->
            Some("Send earlier eligible messages in this session to Honcho?")
          wire.ChangeHonchoSessionRequestActionClone ->
            Some(
              "Copy the enrolled parent conversation through this fork point?",
            )
          _ -> None
        }
        client.Action(
          name,
          name,
          "",
          confirmation,
          [],
          client.Operation(
            ..operation(ops.op_change_honcho_session, binding),
            body: [
              #(
                "/action",
                common.BindingLiteral(
                  wire.encode_change_honcho_session_request_action(action),
                ),
              ),
            ],
          ),
        )
      }),
    ),
  )
  let summary =
    case details.enrolled {
      True -> "Enrolled"
      False -> "Not enrolled"
    }
    <> " · "
    <> int.to_string(details.pending)
    <> " pending"
  let rows = case row {
    None -> []
    Some(b) ->
      [
        Some(common.PageRow(
          "destination",
          "Workspace: " <> b.workspace,
          None,
          common.PageRowTonePlain,
          Some("Endpoint: " <> b.endpoint),
          json.null(),
        )),
        Some(status_row("remote", "Remote session", b.remote)),
        Some(status_row("peers", "Peers", b.human <> " / " <> b.assistant)),
        option.map(details.fork_copy, status_row("fork", "Fork copy", _)),
        timestamp_row("delivered", "Last delivery", b.last_delivery),
        timestamp_row("retry", "Next attempt", b.next_attempt),
      ]
      |> list.filter_map(option.to_result(_, Nil))
  }
  let rows = case details.paused {
    None -> rows
    Some(reason) -> [
      common.PageRow(
        "paused",
        "Delivery paused",
        None,
        common.PageRowToneWarning,
        Some(reason),
        json.null(),
      ),
      ..rows
    ]
  }
  let page =
    client.page("Honcho", summary, "No destination bound", None, controls, rows)
  wire.encode_honcho_session(wire.HonchoSession(details, page))
}

fn status_row(id: String, title: String, value: String) -> common.PageRow {
  common.PageRow(
    id,
    title <> ": " <> value,
    None,
    common.PageRowTonePlain,
    None,
    json.null(),
  )
}

fn timestamp_row(
  id: String,
  title: String,
  value: Int,
) -> option.Option(common.PageRow) {
  case value {
    0 -> None
    _ -> Some(status_row(id, title, albedo_clock.format_rfc3339(value)))
  }
}
