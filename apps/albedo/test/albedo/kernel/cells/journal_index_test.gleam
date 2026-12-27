import albedo/kernel/journal
import albedo/records/history/conversation
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/string

pub fn unfinished_cells_are_found_through_their_index_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) = journal.initialise(storage.host(ledger))
  let assert Ok([plan]) =
    store_fixture.read(
      ledger,
      "EXPLAIN QUERY PLAN SELECT id, source FROM cells
       WHERE session = 's' AND status = 'saved' AND started = 1
       ORDER BY rowid DESC",
      [],
      decode.field(3, decode.string, decode.success),
    )
  assert string.contains(plan, "cells_unfinished")
}
