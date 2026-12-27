//// A kernel from before the rename calls `cells.no_reply` after a daemon
//// upgrade while current kernels call `cells.end_turn`; E2E runs only the
//// current bundle, so both route spellings and the idle refusal stay tested here.

import albedo/kernel/commands/cells
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/command
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic
import gleam/json
import gleam/list
import gleeunit/should

pub fn both_end_turn_and_no_reply_routes_quiet_a_running_turn_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let context = fn(running) {
    command.Context(
      fn(op) {
        case op, running {
          command.QuietTurn(False), True -> Ok(command.JsonState(json.null()))
          command.QuietTurn(False), False ->
            Error(command.Other("no turn is running"))
          _, _ -> Error(command.Other("unexpected operation"))
        }
      },
      "s",
      fn() { Error(Nil) },
    )
  }
  list.each(["cells.end_turn", "cells.no_reply"], fn(method) {
    cells.handle(
      storage.host(ledger),
      inbox.extension_inbox(),
      "s",
      context(True),
      method,
      dynamic.properties([]),
    )
    |> should.equal(Ok(json.null()))
    cells.handle(
      storage.host(ledger),
      inbox.extension_inbox(),
      "s",
      context(False),
      method,
      dynamic.properties([]),
    )
    |> should.equal(Error(#("cell", "no turn is running")))
  })
  assert store.close(ledger) == Ok(Nil)
}
