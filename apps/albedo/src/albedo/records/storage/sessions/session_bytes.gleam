//// Session byte accounting uses the caller's existing SQLite snapshot.

import albedo/generated/sql/kernel/cell_storage_sql
import albedo/generated/sql/records/storage/sessions/session_bytes_sql
import albedo_sqlite/schema
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Layout {
  Current
  Historical
}

/// Read and accumulate the byte counts in the caller's snapshot. Historical
/// layouts may omit newer tables and must have the columns each query uses.
pub fn totals(
  db: sqlight.Connection,
  tables: List(String),
  layout: Layout,
) -> Result(dict.Dict(String, Int), String) {
  use transcript <- result.try(session_bytes_sql.transcript_sizes(db:))
  let totals = add_sizes(dict.new(), transcript)
  use totals <- result.try(case list.contains(tables, "transcript_bodies") {
    True ->
      session_bytes_sql.shared_body_sizes(db:)
      |> result.map(add_sizes(totals, _))
    False -> Ok(totals)
  })

  use totals <- result.try(
    case layout, list.contains(tables, "session_prompts") {
      Historical, False -> Ok(totals)
      _, _ -> {
        use columns <- result.try(
          require_columns(db, "session_prompts", ["session", "kind", "context"]),
        )
        // Older layouts have no column for a compressed context.
        let read_prompts = case list.contains(columns, "context_packed") {
          True -> session_bytes_sql.packed_prompt_sizes
          False -> session_bytes_sql.prompt_sizes
        }
        use sizes <- result.map(read_prompts(db))
        add_sizes(totals, sizes)
      }
    },
  )
  use totals <- result.try(case list.contains(tables, "transcript_traces") {
    False -> Ok(totals)
    True -> {
      use _ <- result.try(
        verify(db, layout, "transcript_traces", [
          "session",
          "cell_id",
          "payload",
        ]),
      )
      use sizes <- result.map(session_bytes_sql.trace_sizes(db:))
      add_sizes(totals, sizes)
    }
  })
  let cell_traces = list.contains(tables, "cell_traces")
  use _ <- result.try(case cell_traces {
    False -> Ok(Nil)
    True -> verify(db, layout, "cell_traces", ["id", "payload"])
  })
  case list.contains(tables, "cells") {
    False -> Ok(totals)
    True -> {
      use columns <- result.try(
        require_columns(db, "cells", ["id", "session", "source", "payload"]),
      )
      let read_cells = case
        list.contains(columns, "source_frame"),
        cell_traces
      {
        True, True -> cell_storage_sql.packed_bytes_with_traces_by_session
        True, False -> cell_storage_sql.packed_bytes_by_session
        False, True -> cell_storage_sql.bytes_with_traces_by_session
        False, False -> cell_storage_sql.bytes_by_session
      }
      use rows <- result.map(read_cells(db))
      add_rows(totals, rows, fn(row) { row.session }, fn(row) { row.bytes })
    }
  }
}

fn verify(
  db: sqlight.Connection,
  layout: Layout,
  table: String,
  required: List(String),
) -> Result(Nil, String) {
  case layout {
    Current -> Ok(Nil)
    Historical -> require_columns(db, table, required) |> result.replace(Nil)
  }
}

pub fn require_columns(
  connection: sqlight.Connection,
  table: String,
  required: List(String),
) -> Result(List(String), String) {
  use found <- result.try(schema.column_names(db: connection, table_name: table))
  let missing = list.filter(required, fn(name) { !list.contains(found, name) })
  case missing {
    [] -> Ok(found)
    _ ->
      Error(
        "unsupported storage layout: "
        <> table
        <> " lacks "
        <> string.join(missing, ", ")
        <> "; use a compatible daemon to inspect or upgrade this database",
      )
  }
}

fn add_sizes(
  totals: dict.Dict(String, Int),
  rows: List(session_bytes_sql.SessionSizeRow),
) -> dict.Dict(String, Int) {
  add_rows(totals, rows, fn(row) { row.session }, fn(row) { row.bytes })
}

fn add_rows(
  totals: dict.Dict(String, Int),
  rows: List(row),
  session: fn(row) -> Option(String),
  bytes: fn(row) -> Int,
) -> dict.Dict(String, Int) {
  list.fold(rows, totals, fn(totals, row) {
    case session(row) {
      Some(id) ->
        dict.upsert(totals, id, fn(previous) {
          option.unwrap(previous, 0) + bytes(row)
        })
      None -> totals
    }
  })
}
