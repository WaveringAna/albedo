//// Malformed statistics must not break cell results. The host route and a
//// real journal exercise the race between a late finish and a replayed reply.

import albedo/kernel as python
import albedo/kernel/commands/cells
import albedo/kernel/driver/driver_codec
import albedo/kernel/journal
import albedo/kernel/protocol/cell_status
import albedo/observation/metrics_fixture
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_property
import albedo_protect
import albedo_sdk/command
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import qcheck

fn aggregate() -> Dynamic {
  dynamic.properties([
    #(dynamic.string("stage"), dynamic.string("runtime_error")),
    #(dynamic.string("spawn_ok"), dynamic.int(1)),
    #(dynamic.string("spawn_missing"), dynamic.int(2)),
    #(dynamic.string("spawn_invalid"), dynamic.int(3)),
    #(dynamic.string("start_ok"), dynamic.int(4)),
    #(dynamic.string("start_missing"), dynamic.int(5)),
    #(dynamic.string("start_invalid"), dynamic.int(65_535)),
    #(dynamic.string("saturated"), dynamic.bool(True)),
  ])
}

fn validation() -> Dynamic {
  dynamic.properties([
    #(dynamic.string("parallel_argument"), dynamic.int(1)),
    #(dynamic.string("display_content"), dynamic.int(2)),
    #(dynamic.string("output_limit"), dynamic.int(3)),
    #(dynamic.string("run_timeout"), dynamic.int(4)),
    #(dynamic.string("repeated"), dynamic.int(6)),
  ])
}

fn put(object: Dynamic, key: String, value: Dynamic) -> Dynamic {
  driver_codec.maps_put(dynamic.string(key), value, object)
}

fn report(frame: Dynamic) -> python.Report {
  let assert Ok(reply) = decode.run(frame, python.report_decoder())
  reply
}

pub fn disabled_or_malformed_observations_leave_the_reply_alone_test() -> Nil {
  let frame = driver_codec.done_map("c", cell_status.Failed, 1.5, "output")
  let old = report(frame)
  let read = fn(data) { report(put(frame, "cell_metrics_v1", data)) }
  assert old.observation == None
  assert read(aggregate()) == old
  let both = fn(data, errors) {
    frame
    |> put("cell_metrics_v1", data)
    |> put("binding_errors_v1", errors)
    |> report
  }
  assert both(aggregate(), validation()) == old

  use _registry <- metrics_fixture.record()
  assert report(put(frame, "binding_errors_v1", validation())) == old
  let bad =
    qcheck.from_generators(qcheck.map(qcheck.string(), dynamic.string), [
      qcheck.map(qcheck.bool(), dynamic.bool),
      qcheck.map(qcheck.float(), dynamic.float),
      qcheck.map(
        qcheck.generic_list(qcheck.uniform_int(), qcheck.bounded_int(0, 20)),
        fn(ns) { dynamic.list(list.map(ns, dynamic.int)) },
      ),
    ])
  use #(n, junk) <- albedo_property.run(
    64,
    qcheck.tuple2(
      qcheck.from_generators(qcheck.return(0), [qcheck.bounded_int(0, 65_535)]),
      bad,
    ),
  )
  let data = put(aggregate(), "spawn_ok", dynamic.int(n))
  let valid = read(data)
  assert valid.outcome == old.outcome
  assert valid.observation != None
  list.each(
    [
      junk,
      put(data, "stage", dynamic.string("unknown")),
      put(data, "start_missing", junk),
      put(data, "start_invalid", dynamic.int(65_536 + n)),
      put(data, "spawn_ok", dynamic.int(-1 - n)),
      put(data, "extra", junk),
      driver_codec.maps_without([dynamic.string("saturated")], data),
      put(data, "saturated", dynamic.int(1)),
    ],
    fn(malformed) {
      assert read(malformed) == old
      assert both(malformed, validation()) == old
    },
  )

  // Invalid siblings leave the entire old report intact, not just its outcome.
  let errors = validation()
  let extended = both(data, errors)
  assert extended.outcome == old.outcome
  assert extended.observation != None
  assert extended.observation != valid.observation
  list.each(
    [
      junk,
      put(errors, "parallel_argument", dynamic.int(-1 - n)),
      put(errors, "display_content", dynamic.int(65_536 + n)),
      put(errors, "output_limit", junk),
      driver_codec.maps_without([dynamic.string("run_timeout")], errors),
      put(errors, "repeated", junk),
      put(errors, "extra", junk),
    ],
    fn(malformed) {
      assert both(data, malformed) == valid
    },
  )
}

pub fn only_first_terminal_observations_count_and_none_are_stored_test() -> Nil {
  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(db) == Ok(Nil)
  })
  let scope = storage.host(db)
  let assert Ok(Nil) = journal.initialise(scope)
  let assert Ok(Nil) = conversation.initialise(db)
  let settle = fn(frame) {
    let reply = report(frame)
    journal.settle(scope, reply.outcome.id, Ok(reply), [], Some(#("s", "pass")))
  }
  let background = driver_codec.done_map("c", cell_status.Backgrounded, 0.1, "")
  let observed = fn(frame) {
    frame
    |> put("cell_metrics_v1", aggregate())
    |> put("binding_errors_v1", validation())
  }
  assert settle(observed(background)) == Ok(Nil)
  assert count(metric.BindingCovered) == 0
  assert count(metric.ValidationCovered) == 0

  // Detached completions arrive via cells.finish, not the foreground caller.
  let done = driver_codec.done_map("c", cell_status.Failed, 1.5, "output")
  let frame = observed(done)
  let context =
    command.Context(fn(_) { panic as "unexpected state access" }, "s", fn() {
      Error(Nil)
    })
  let finish = fn(id, outcome) {
    cells.handle(
      scope,
      inbox.extension_inbox(),
      "s",
      context,
      "cells.finish",
      dynamic.properties([
        #(dynamic.string("id"), dynamic.string(id)),
        #(dynamic.string("outcome"), outcome),
      ]),
    )
  }
  let assert Ok(_) = finish("c", frame)
  assert settle(frame) == Error(journal.already_finished)
  let assert Ok(saved) = journal.get(scope, "c")
  assert saved.outcome == Some(Ok(report(done).outcome))

  // cells.run normally shares its enclosing execution's aggregate.
  let assert Ok(copy) = journal.prepare(scope, "c", [], True)
  let copy_id = dynamic.string(copy.id)
  let assert Ok(_) = finish(copy.id, put(background, "id", copy_id))
  assert count(metric.BindingNested) == 0
  let nested = put(done, "id", copy_id)
  let assert Ok(_) = finish(copy.id, nested)
  let assert Error(#("finished", _)) = finish(copy.id, nested)
  assert count(metric.BindingNested) == 1
  assert count(metric.BindingMissing) == 0
  let plain = driver_codec.done_map("old", cell_status.Succeeded, 1.0, "")
  assert settle(plain) == Ok(Nil)
  let malformed = put(frame, "id", dynamic.string("bad"))
  let bad = put(aggregate(), "start_invalid", dynamic.int(-1))
  assert settle(put(malformed, "cell_metrics_v1", bad)) == Ok(Nil)
  assert count(metric.BindingMissing) == 2
  assert count(metric.BindingCovered) == 1
  assert count(metric.BindingSaturated) == 1
  assert count(metric.StageRuntimeError) == 1
  assert count(metric.SpawnOk) == 1
  assert count(metric.SpawnMissing) == 2
  assert count(metric.SpawnInvalid) == 3
  assert count(metric.StartOk) == 4
  assert count(metric.StartMissing) == 5
  assert count(metric.StartInvalid) == 65_535
  assert count(metric.ValidationCovered) == 1
  assert count(metric.ValidationMissing) == 0
  assert count(metric.ValidationParallel) == 1
  assert count(metric.ValidationDisplay) == 2
  assert count(metric.ValidationOutput) == 3
  assert count(metric.ValidationTimeout) == 4
  assert count(metric.ValidationRepeated) == 6

  let ordinary =
    aggregate()
    |> put("stage", dynamic.string("ok"))
    |> put("start_invalid", dynamic.int(0))
    |> put("saturated", dynamic.bool(False))
  let next =
    driver_codec.done_map("next", cell_status.Succeeded, 1.0, "")
    |> put("cell_metrics_v1", ordinary)
  assert settle(next) == Ok(Nil)
  assert count(metric.ValidationMissing) == 1
  assert count(metric.StageOk) == 1
  assert count(metric.SpawnMissing) == 4
  assert count(metric.BindingCovered) == 2
  assert count(metric.BindingSaturated) == 1

  let broken =
    next
    |> put("id", dynamic.string("broken"))
    |> put(
      "binding_errors_v1",
      put(validation(), "repeated", dynamic.int(65_536)),
    )
  assert settle(broken) == Ok(Nil)
  assert settle(broken) == Error(journal.already_finished)
  assert count(metric.BindingCovered) == 3
  assert count(metric.StageOk) == 2
  assert count(metric.SpawnMissing) == 6
  assert count(metric.ValidationMissing) == 2
  assert count(metric.ValidationCovered) == 1
  assert count(metric.ValidationParallel) == 1

  // A parent is not a reason to discard a valid execution aggregate.
  let assert Ok(own) = journal.prepare(scope, "c", [], True)
  let saturated =
    validation()
    |> put("parallel_argument", dynamic.int(0))
    |> put("display_content", dynamic.int(65_535))
    |> put("repeated", dynamic.int(65_535))
  let own_frame =
    frame
    |> put("id", dynamic.string(own.id))
    |> put("binding_errors_v1", saturated)
  let assert Ok(_) = finish(own.id, own_frame)
  assert count(metric.BindingCovered) == 4
  assert count(metric.ValidationCovered) == 2
  assert count(metric.ValidationMissing) == 2
  assert count(metric.ValidationParallel) == 1
  assert count(metric.ValidationDisplay) == 2 + 65_535
  assert count(metric.ValidationRepeated) == 6 + 65_535
  assert count(metric.BindingSaturated) == 2
  assert count(metric.StageRuntimeError) == 2
  assert count(metric.BindingNested) == 1
  assert count(metric.BindingMissing) == 2
}
