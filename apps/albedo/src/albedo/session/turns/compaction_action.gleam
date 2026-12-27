//// Identified compaction intent and durable receipt encoding. The session
//// actor admits and completes work; the HTTP adapter reads these receipts.

import albedo/records/storage/operations
import albedo/records/turn
import albedo_sdk/http_api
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
  state: String,
  report: Option(turn.CompactionReport),
) -> String {
  json.object([
    #("id", json.string(id)),
    #("session_id", json.string(session)),
    #("state", json.string(state)),
    #("result", json.nullable(report, result)),
  ])
  |> json.to_string
}

fn result(report: turn.CompactionReport) -> json.Json {
  json.object([
    #("selection_applied", json.bool(report.selection_applied)),
    #(
      "effective_strategy",
      json.nullable(report.effective_strategy, json.string),
    ),
    #("state", json.string(report.state)),
    #(
      "observation",
      json.nullable(report.observation, fn(value) {
        json.object([
          #(
            "strategy",
            json.nullable(
              option.map(value.observed, fn(observed) { observed.strategy }),
              json.string,
            ),
          ),
          #("evicted_entries", json.int(value.evicted)),
          #(
            "summary",
            json.string(http_api.scalar_prefix(value.summary, 32_768)),
          ),
        ])
      }),
    ),
    #(
      "failure",
      json.nullable(report.failure, http_api.reason("compaction_failed", _)),
    ),
  ])
}
