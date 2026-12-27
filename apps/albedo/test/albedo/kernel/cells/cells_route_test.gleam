//// Kernels of three ages end a turn: one from before the rename calls
//// `cells.no_reply`, one from before the turn's id was sent names no turn, and
//// a current one names the turn that ran the cell. E2E runs only the current
//// bundle, so every spelling and the refusals stay tested here.

import albedo/kernel/commands/cells
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/command
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/json
import gleam/list
import gleam/option.{None, Some}

pub fn end_turn_quiets_the_turn_the_kernel_names_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let context =
    command.Context(
      fn(op) {
        case op {
          command.QuietTurn(None, False) ->
            Ok(command.JsonState(json.string("running")))
          command.QuietTurn(Some("t1"), False) ->
            Ok(command.JsonState(json.string("t1")))
          _ -> Error(command.Other("refused"))
        }
      },
      "s",
      fn() { Error(Nil) },
    )
  let call = fn(method, args: List(#(String, Dynamic))) {
    cells.handle(
      storage.host(ledger),
      inbox.extension_inbox(),
      "s",
      context,
      method,
      dynamic.properties(
        list.map(args, fn(arg) { #(dynamic.string(arg.0), arg.1) }),
      ),
    )
  }
  list.each(["cells.end_turn", "cells.no_reply"], fn(method) {
    assert call(method, []) == Ok(json.string("running"))
    assert call(method, [#("turn", dynamic.string("t1"))])
      == Ok(json.string("t1"))
    assert call(method, [#("turn", dynamic.string("t2"))])
      == Error(#("cell", "refused"))
    // A turn the daemon cannot read must not fall back to the running one.
    assert call(method, [#("turn", dynamic.int(1))])
      == Error(#("cell", "invalid cell arguments"))
  })
  assert store.close(ledger) == Ok(Nil)
}
