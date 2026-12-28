//// Move routes on the source daemon: the preflight a client asks before it
//// offers a move and the move itself (`transfer/moves.gleam` drives it); and
//// on a target, the protocol a forwarding daemon checks and the occurrences
//// a source reports as it finishes.

import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/http/transfer/http_transfers
import albedo/platform/refusal
import albedo/records/transfer/moves
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/session/registry
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/transfer
import albedo_wire/common
import albedo_wire/transfers as wire
import albedo_wire_params as params
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/list
import gleam/option.{Some}
import gleam/result
import mist

fn failure(error: transfers.Refusal) -> sdk_http_api.Failure {
  refusal.failure(refusal.MoveTransfer(error.code, error.detail))
}

fn host(
  registry: Subject(registry.Message),
) -> Result(runtime.Runtime, sdk_http_api.Failure) {
  registry.host(registry) |> result.map_error(refusal.failure)
}

fn reply_move(
  status: Int,
  move: moves.Move,
) -> Result(response.Response(mist.ResponseData), transfers.Refusal) {
  use bindings <- result.try(list.try_map(move.bindings, binding))
  let record =
    wire.Move(
      id: move.id,
      session_id: move.session,
      target: move.target,
      state: case move.state {
        moves.Checking -> wire.MoveStateChecking
        moves.Exporting -> wire.MoveStateExporting
        moves.Copying -> wire.MoveStateCopying
        moves.Activating -> wire.MoveStateActivating
        moves.Checklist -> wire.MoveStateChecklist
        moves.Active -> wire.MoveStateActive
        moves.Failed -> wire.MoveStateFailed
      },
      reason: move.reason,
      progress: wire.MoveProgress(
        bytes_done: move.bytes_done,
        bytes_total: move.bytes_total,
      ),
      error: option.map(move.error, fn(error) {
        common.SafeReason(code: error.code, detail: error.detail)
      }),
      target_session_id: move.target_session,
      target_home: move.target_home,
      lost: move.lost,
      bindings:,
    )
  Ok(sdk_http_api.reply(status, wire.encode_move(record)))
}

fn binding(
  value: moves.Binding,
) -> Result(wire.MoveBinding, transfers.Refusal) {
  let found = value.found
  // Letters are transferable occurrences, never bindings to disarm.
  use kind <- result.try(
    wire.move_binding_kind_from_string(transfer.kind_name(found.kind))
    |> result.replace_error(transfers.Refusal(
      "transfer_state",
      "unknown move binding",
    )),
  )
  Ok(wire.MoveBinding(
    kind:,
    id: found.id,
    label: found.label,
    detail: found.detail,
    old_url: found.old_url,
    new_url: found.new_url,
    status: case value.status {
      moves.Pending -> wire.MoveBindingStatusPending
      moves.Disarmed -> wire.MoveBindingStatusDisarmed
      moves.DisarmFailed -> wire.MoveBindingStatusFailed
    },
    error: value.error,
  ))
}

/// `GET /transfers/protocol`: the transfer protocol this daemon speaks, which
/// a daemon forwarding mail here checks (`relays.reach`).
pub fn protocol() -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    200,
    wire.encode_get_transfer_protocol_response200(
      wire.GetTransferProtocolResponse200(protocol: transfer.protocol),
    ),
  )
}

/// `GET /transfers/preflight?session_id=&target=`: whether the session could
/// move there now; a target out of reach is `available: false`, not an error.
pub fn preflight(
  config: registry.Config,
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use query <- result.try(sdk_http_api.decode_query_request(
      req,
      params.decode_get_transfer_preflight_query,
    ))
    use host <- result.try(host(registry))
    use found <- result.try(
      moves.preflight(
        runtime.ledger(host),
        config.home,
        http_transfers.adapters(host),
        query.session_id,
        query.target,
      )
      |> result.map_error(failure),
    )
    Ok(sdk_http_api.reply(
      200,
      wire.encode_transfer_preflight(wire.TransferPreflight(
        available: found.available,
        reason: found.reason,
        code: option.map(found.code, Some),
        target_daemon: wire.TransferTargetDaemon(
          host: found.host,
          protocol: found.protocol,
          home: found.home,
        ),
        sessions: found.sessions,
        runs_there: list.map(found.runs_there, fn(run) {
          wire.TransferRunsThere(
            session_id: run.session,
            name: run.name,
            ok: run.ok,
            profile: run.profile,
            model: run.model,
            reason: run.reason,
            alternatives: run.alternatives,
          )
        }),
      )),
    ))
  })
}

/// `POST /sessions/{id}/move` with `{"transfer_id", "target"}` and optional
/// `profiles` (session id to the target's profile): 202 and the move, which
/// goes on whether or not the client stays.
pub fn start(
  config: registry.Config,
  registry: Subject(registry.Message),
  session: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    // Moving an editor-owned session takes it from the editor, so only the
    // attachment holder may, as for its configuration.
    use _ <- result.try(http_acp.guard_unless_holder(registry, session, req))
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.move_session_to_daemon_request_decoder(),
    ))
    use host <- result.try(host(registry))
    moves.start(
      config.home,
      runtime.ledger(host),
      http_transfers.adapters(host),
      body.transfer_id,
      session,
      body.target,
      option.map(body.profiles, dict.to_list) |> option.unwrap([]),
    )
    |> result.try(reply_move(202, _))
    |> result.map_error(failure)
  })
}

/// `GET /transfers/{id}`: a move this daemon drives.
pub fn read(
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use host <- result.try(host(registry))
    moves.read(runtime.ledger(host), id)
    |> result.try(reply_move(200, _))
    |> result.map_error(failure)
  })
}

/// `POST /transfers/{id}/finish`: disarms the source's bindings and finishes
/// the move; the move as it stands after the attempt.
pub fn finish(
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use host <- result.try(host(registry))
    moves.finish(runtime.ledger(host), http_transfers.adapters(host), id)
    |> result.try(reply_move(200, _))
    |> result.map_error(failure)
  })
}

/// `POST /transfers/{id}/import/occurrences` on the target: what the source
/// delivered after its export, for this daemon to skip.
pub fn occurrences(
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.transfer_occurrences_decoder(),
    ))
    use host <- result.try(host(registry))
    transfers.record_occurrences(
      runtime.ledger(host),
      core_transfer.adapters(runtime.installed(host)),
      id,
      list.map(body.occurrences, fn(item) {
        let kind = case item.kind {
          wire.TransferOccurrenceKindSchedule -> transfer.Schedule
          wire.TransferOccurrenceKindWebhook -> transfer.Webhook
          wire.TransferOccurrenceKindLetter -> transfer.Letter
        }
        transfer.Occurrence(
          kind,
          item.origin,
          item.key,
          option.flatten(item.detail),
        )
      }),
    )
    |> result.map(fn(recorded) {
      sdk_http_api.reply(
        200,
        wire.encode_record_transfer_occurrences_response200(
          wire.RecordTransferOccurrencesResponse200(recorded:),
        ),
      )
    })
    |> result.map_error(failure)
  })
}
