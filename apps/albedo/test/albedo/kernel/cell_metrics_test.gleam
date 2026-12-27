//// The initial tool reply, not the eventual journal outcome, determines the
//// cell metric. Stand in for the driver so backgrounding needs no wall timer.

import albedo/kernel as python
import albedo/kernel/commands/python_tool
import albedo/kernel/driver
import albedo/kernel/journal
import albedo/observation/metrics_fixture
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_model as types
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

fn answer(
  expected_source: Option(String),
  expected_turn: Option(String),
  response: Result(String, driver.Error),
) -> python.Kernel {
  process.spawn_unlinked(fn() {
    let requests =
      process.unsafely_create_subject(
        process.self(),
        atom.to_dynamic(atom.create("albedo_kernel")),
      )
    let assert Ok(driver.Execute(reply:, save:, data:, ..)) =
      process.receive(requests, 5000)
    assert save == expected_source
    let frame = {
      use turn <- decode.field("turn", decode.optional(decode.string))
      use enabled <- decode.field("cell_metrics_v1", decode.bool)
      decode.success(#(turn, enabled))
    }
    assert json.parse(data, frame) == Ok(#(expected_turn, True))
    process.send(reply, response)
  })
}

fn outcome(status: String) -> Result(String, driver.Error) {
  Ok(
    "{\"id\":\"s/"
    <> status
    <> "\",\"status\":\""
    <> status
    <> "\",\"output\":\"\",\"value\":\"\",\"truncated\":false}",
  )
}

pub fn only_dispatched_model_cells_are_timed_and_each_reply_counts_once_test() -> Nil {
  use registry <- metrics_fixture.record()
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
  })
  let scope = storage.host(ledger)
  let assert Ok(Nil) = journal.initialise(scope)
  let tool = python_tool.tool()
  let context = fn(kernel, call_id) {
    extension.Context(
      session: "s",
      kernel:,
      call_id:,
      turn: Some("current"),
      workspace: "/tmp",
      images: types.any_images,
      clip_room: types.any_images.clip_budget,
      storage: scope,
    )
  }
  let assert Error(python.Busy) =
    python.execute_saved(
      answer(None, None, Error(driver.Busy)),
      "internal",
      None,
      "pass",
      1000,
      types.any_images,
      types.any_images.clip_budget,
      False,
      python.RuntimeCell,
    )
  assert metrics_fixture.value(registry, metric.CellBusy) == 0

  let invalid = context(process.spawn_unlinked(fn() { Nil }), "invalid")
  list.each(
    [
      "{}",
      "{\"code\":\"pass\",\"timeout_ms\":\"bad\"}",
      "{\"code\":\"pass\",\"timeout_ms\":0}",
    ],
    fn(args) {
      let assert Ok(extension.Output(failed: True, ..)) =
        tool.invoke(invalid, args)
      Nil
    },
  )
  assert metrics_fixture.value(registry, metric.CellInvalid) == 3
  assert metrics_fixture.samples(registry, metric.CellReply) == 0

  let replies = [
    #("backgrounded", outcome("backgrounded"), metric.CellBackgrounded, False),
    #("error", outcome("error"), metric.CellFailed, True),
    #("interrupted", outcome("interrupted"), metric.CellInterrupted, True),
    #("busy", Error(driver.Busy), metric.CellBusy, True),
    #("detached", Error(driver.Detached), metric.CellDetached, True),
    #("lost", Error(driver.Lost), metric.CellLost, True),
    #("unreadable", Ok("{}"), metric.CellUnavailable, True),
    #("ok", outcome("ok"), metric.CellSucceeded, False),
  ]
  list.each(replies, fn(row) {
    let #(id, reply, counter, failed) = row
    let ctx = context(answer(Some("pass"), Some("current"), reply), id)
    let assert Ok(output) = tool.invoke(ctx, "{\"code\":\"pass\"}")
    assert output.failed == failed
    assert metrics_fixture.value(registry, counter) == 1
  })
  let assert Some(extension.Output(failed: False, ..)) =
    tool.recover(extension.Context(..invalid, call_id: "ok", turn: None))
  assert metrics_fixture.value(registry, metric.CellSucceeded) == 1
  assert metrics_fixture.samples(registry, metric.CellReply)
    == list.length(replies)
}
