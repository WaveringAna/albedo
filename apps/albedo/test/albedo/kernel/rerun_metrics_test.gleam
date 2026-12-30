//// Detect duplicate settlements and false repairs. Only the real host route
//// sees a saved parent; only a store can roll back a finish after writing it.

import albedo/kernel as python
import albedo/kernel/commands/cells
import albedo/kernel/journal
import albedo/observation/metrics_fixture
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_protect
import albedo_sdk/command
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

pub fn only_committed_outcomes_count_and_reruns_need_a_saved_parent_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(db) == Ok(Nil)
  })
  let scope = storage.host(db)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(Nil) = conversation.initialise(db)
  let context =
    command.Context(fn(_) { panic as "unexpected state access" }, "s", fn() {
      Error(Nil)
    })
  let call = fn(method, id, fields) {
    cells.handle(
      scope,
      inbox.extension_inbox(),
      "s",
      context,
      method,
      dynamic.properties([#(dynamic.string("id"), dynamic.string(id)), ..fields]),
    )
  }
  let finish = fn(id, status, extra) {
    let outcome =
      dynamic.properties([
        #(dynamic.string("id"), dynamic.string(id)),
        #(dynamic.string("status"), dynamic.string(status)),
        #(dynamic.string("output"), dynamic.string("")),
        #(dynamic.string("value"), dynamic.string("")),
        #(dynamic.string("truncated"), dynamic.bool(False)),
        ..extra
      ])
    call("cells.finish", id, [#(dynamic.string("outcome"), outcome)])
  }
  let replacements = #(dynamic.string("replacements"), dynamic.list([]))
  let prepare = fn(id, allow) {
    call("cells.prepare", id, [
      replacements,
      #(dynamic.string("allow_partial"), dynamic.bool(allow)),
    ])
  }
  let source_key = "source_failed_v1"
  let echo_source = fn(failed) {
    [#(dynamic.string(source_key), dynamic.bool(failed))]
  }
  let rerun = fn(id) {
    let assert Ok(saved) = prepare(id, True)
    let decoder = {
      use copy <- decode.field("id", decode.string)
      use extra <- decode.optional_field(
        source_key,
        [],
        decode.map(decode.bool, echo_source),
      )
      decode.success(#(copy, extra))
    }
    let assert Ok(copy) = json.parse(json.to_string(saved), decoder)
    copy
  }

  let assert Ok(id) = journal.begin(scope, "s", "pass")
  // A copy saved without metrics carries no hint, even after reattachment.
  let assert #(old, []) = rerun(id)
  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let assert Ok(Nil) = journal.mark_started(scope, id, None)
  let assert Ok(_) = finish(id, "backgrounded", [])
  let assert Ok(_) = finish(id, "error", echo_source(True))
  assert count(metric.SettledError) == 1
  assert count(metric.RerunFailed(metric.FailedSource)) == 0

  let assert Ok(_) = call("cells.draft", id, [replacements])
  let assert Error(_) = prepare(id, False)
  assert count(metric.RerunSaved) == 0
  assert count(metric.RerunRejected) == 1
  let #(copy, source) = rerun(id)
  assert count(metric.RerunAfterFailure) == 1
  let assert Ok(_) = finish(copy, "backgrounded", source)
  assert count(metric.RerunSucceeded(metric.FailedSource)) == 0
  let assert Ok(_) = finish(copy, "ok", source)
  let assert Error(#("finished", _)) = finish(copy, "ok", source)
  assert count(metric.RerunSucceeded(metric.FailedSource)) == 1
  assert count(metric.SettledSuccess) == 1

  let #(again, prior_success) = rerun(copy)
  let assert Ok(_) = finish(again, "ok", prior_success)
  assert count(metric.RerunSucceeded(metric.OtherSource)) == 1
  let #(bad, good_source) = rerun(copy)
  let assert Ok(_) = finish(bad, "error", good_source)
  let #(retry, bad_source) = rerun(bad)
  let assert Ok(_) = finish(retry, "interrupted", bad_source)
  assert count(metric.RerunSaved) == 4
  assert count(metric.RerunAfterFailure) == 2
  assert count(metric.RerunFailed(metric.OtherSource)) == 1
  assert count(metric.RerunInterrupted(metric.FailedSource)) == 1
  assert count(metric.SettledError) == 2
  assert count(metric.SettledInterrupted) == 1

  let assert Ok(_) = finish(old, "ok", [])
  let #(malformed, _) = rerun(id)
  let assert Ok(_) =
    finish(malformed, "ok", [
      #(dynamic.string(source_key), dynamic.string("true")),
    ])
  assert count(metric.RerunSucceeded(metric.UnknownSource)) == 2
  assert count(metric.RerunSucceeded(metric.FailedSource)) == 1

  // Fail after the outcome update but before it commits, then retry.
  let assert Ok(Nil) =
    journal.settle(
      scope,
      "pending",
      Error(python.Detached),
      [],
      Some(#("s", "pass")),
    )
  let assert Ok(Nil) = store_fixture.write(db, "DROP TABLE cell_traces", [])
  let assert Error(_) =
    journal.settle(
      scope,
      "pending",
      Error(python.Lost),
      [#("pending", dynamic.properties([]))],
      None,
    )
  assert count(metric.SettledUnavailable) == 0
  let assert Ok(Nil) = journal.finish(scope, "pending", Error(python.Lost))
  assert count(metric.SettledUnavailable) == 1
}
