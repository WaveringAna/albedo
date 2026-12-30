//// The SQL the rest of the daemon runs on the cell journal's `cells` and
//// `cell_traces` tables: storage accounting, session deletion and image
//// release. The kernel's transfer declaration (`kernel/transfer`) and the storage report
//// also name these tables, so keep their SQL in step with this module.

import albedo/generated/sql/kernel/cell_storage_sql
import albedo/kernel/cell_codec
import gleam/list
import gleam/option
import gleam/result
import sqlight

/// Removes a session's cells and traces and returns the image hashes they held.
pub fn delete_session(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  use hashes <- result.try(session_hashes(db, session))
  use _ <- result.try(cell_storage_sql.delete_session(db:, session:))
  cell_storage_sql.delete_session_cells(db:, session:) |> result.replace(hashes)
}

/// Every cell payload that names a stored image, through `cells_images`; none
/// when the cells table has not been created.
pub fn image_payloads(
  db: sqlight.Connection,
) -> Result(List(BitArray), String) {
  use <- when_cells(db)
  cell_storage_sql.image_payloads(db: db)
}

fn when_cells(
  db: sqlight.Connection,
  read: fn() -> Result(List(a), String),
) -> Result(List(a), String) {
  use tables <- result.try(cell_storage_sql.when_cells(db: db))
  case list.is_empty(tables) {
    True -> Ok([])
    False -> read()
  }
}

/// Image hashes a session's cells hold, read before deletion when the table exists.
pub fn session_hashes(
  db: sqlight.Connection,
  session: String,
) -> Result(List(String), String) {
  use payloads <- result.map(cell_storage_sql.session_hashes(db:, session:))
  list.flat_map(payloads, cell_codec.hashes) |> list.unique
}

/// Checks for the optional cell table once, then reads the requested sessions.
pub fn export_image_hashes(
  db: sqlight.Connection,
  sessions: List(String),
) -> Result(List(String), String) {
  use <- when_cells(db)
  list.try_map(sessions, session_hashes(db, _)) |> result.map(list.flatten)
}

pub fn image_payloads_of(
  db: sqlight.Connection,
  session: String,
) -> Result(List(#(String, BitArray)), String) {
  use <- when_cells(db)
  cell_storage_sql.image_payloads_of(db: db, session: session)
  |> result.map(
    list.map(_, fn(row) {
      let cell_id = row.cell_id
      let payload = row.payload
      #(cell_id, payload)
    }),
  )
}

/// The finished cells of one tool call: the cell with this id and its nested
/// ones (`<id>-...`), as (cell id, payload).
pub fn payloads_of_call(
  db: sqlight.Connection,
  id: String,
) -> Result(List(#(String, BitArray)), String) {
  // The primary key bounds the nested cells by their common id prefix.
  cell_storage_sql.payloads_of_call(
    db:,
    id:,
    nested_start: id <> "-",
    nested_end: id <> ".",
  )
  |> result.map(list.map(_, fn(row) { #(row.id, row.payload) }))
}

pub fn write_payload(
  db: sqlight.Connection,
  id: String,
  payload: BitArray,
) -> Result(Nil, String) {
  cell_storage_sql.write_payload(db: db, payload: option.Some(payload), id: id)
}
