//// Identified compaction intent and durable receipt encoding. The session
//// actor admits and completes work; the HTTP adapter reads these receipts.

import albedo/observation/events
import albedo/records/storage/operations
import albedo/records/turn
import albedo_wire/sessions as wire
import gleam/json
import gleam/option.{type Option, None}

pub fn request(
  id: String,
  session: String,
  strategy: Option(String),
) -> operations.Request {
  operations.Request(
    id,
    operations.fingerprint(
      json.nullable(strategy, json.string) |> json.to_string,
    ),
    operations.Recorded("compaction"),
    session,
    None,
  )
}

pub fn receipt(
  id: String,
  session: String,
  state: wire.CompactionReceiptState,
  report: Option(turn.CompactionReport),
) -> String {
  wire.CompactionReceipt(
    id:,
    session_id: session,
    state:,
    result: option.map(report, compaction_result),
  )
  |> wire.encode_compaction_receipt
  |> json.to_string
}

fn compaction_result(report: turn.CompactionReport) -> wire.CompactionResult {
  wire.CompactionResult(
    selection_applied: report.selection_applied,
    effective_strategy: report.effective_strategy,
    state: report.state,
    observation: option.map(report.observation, fn(value) {
      events.compaction_observation(
        value.observed,
        value.evicted,
        value.summary,
      )
    }),
    failure: option.map(report.failure, events.reason("compaction_failed", _)),
  )
}
