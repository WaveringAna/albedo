//// Core's reads for trace exports (`sdk/trace_source`): transcript rows with
//// what their submissions recorded, and provider requests without accounts.

import albedo/generated/sql/records/storage/transcript/trace_rows_sql
import albedo/records/storage/operations
import albedo_sdk/core_tables.{type TraceRequest, type TraceRow}
import albedo_sqlite
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

const page_rows = 128

pub fn operations() -> core_tables.Trace {
  core_tables.Trace(
    boundary: fn(db, session) {
      trace_rows_sql.boundary(db:, session:)
      |> result.map(fn(rows) {
        case rows {
          [row, ..] -> #(row.upper, row.request_upper)
          [] -> #(0, 0)
        }
      })
    },
    newest_user: fn(db, session, upper) {
      trace_rows_sql.newest_user(db:, session:, upper:)
      |> albedo_sqlite.optional_first
    },
    sizes: fn(db, session, after, upper) {
      trace_rows_sql.sizes(db:, session:, after:, upper:, limit: page_rows)
      |> result.map(list.map(_, fn(row) { #(row.seq, row.bytes) }))
    },
    rows:,
    requests:,
  )
}

fn rows(
  db: sqlight.Connection,
  session: String,
  after: Int,
  upper: Int,
) -> Result(List(TraceRow), String) {
  trace_rows_sql.rows(db:, session:, after:, upper:)
  |> result.map(
    list.map(_, fn(row) {
      core_tables.TraceRow(
        seq: row.seq,
        payload: row.payload,
        timestamp: row.timestamp,
        thought_ms: row.thought_ms,
        phase: row.phase,
        kind: row.row_kind,
        tool_title: row.tool_title,
        tool_failed: row.tool_failed != 0,
        turn_id: row.turn_id,
        input_id: row.input_id,
        produced_by: row.produced_by,
        first_sent_by: row.first_sent_by,
        files: case row.display {
          Some(display) ->
            operations.decode_display(display).files
            |> list.map(fn(file) { #(file.name, file.bytes) })
          None -> []
        },
      )
    }),
  )
}

fn requests(
  db: sqlight.Connection,
  session: String,
  range: core_tables.RequestRange,
) -> Result(List(TraceRequest), String) {
  trace_rows_sql.requests(
    db:,
    session:,
    first: range.first,
    upper: range.upper,
    after: range.after,
    request_upper: range.request_upper,
    limit: range.limit,
  )
  |> result.map(
    list.map(_, fn(row) {
      core_tables.TraceRequest(
        id: row.id,
        position: row.seq,
        kind: row.kind,
        profile: row.profile,
        provider: row.provider,
        model: row.model,
        effort: row.effort,
        started_ms: row.started_ms,
        finished_ms: row.finished_ms,
        outcome: row.outcome,
        status: row.status,
        input_tokens: row.input_tokens,
        cached_input_tokens: row.cached_input_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        output_tokens: row.output_tokens,
        reasoning_tokens: row.reasoning_tokens,
        total_tokens: row.total_tokens,
      )
    }),
  )
}
