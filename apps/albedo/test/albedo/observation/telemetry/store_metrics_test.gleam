//// Only a real store can show whether a batch retry looks like a second
//// wait, or whether the two read pools report each other's admissions.

import albedo/observation/metrics_fixture
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_protect
import albedo_sdk/store
import gleam/erlang/process
import gleam/option
import sqlight

// A missing parent fails at COMMIT, after both callbacks have run.
const schema =
  "PRAGMA foreign_keys=ON;
CREATE TABLE links(id INTEGER PRIMARY KEY, parent INTEGER REFERENCES links(id)
  DEFERRABLE INITIALLY DEFERRED);
INSERT INTO links VALUES(1, NULL);"

pub fn fallback_repeats_callback_attempts_but_not_queue_waits_test() -> Nil {
  let assert Ok(ledger) =
    store_fixture.start_with_schema(":memory:", schema, core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
  })
  use registry <- metrics_fixture.record()
  let assert Ok(Nil) = batch(ledger, 1)
  assert metrics_fixture.value(registry, metric.StoreBatchCommitted) == 1
  let assert Error(_) = batch(ledger, 0)
  assert metrics_fixture.value(registry, metric.StoreBatchFallback) == 1
  assert metrics_fixture.value(registry, metric.StoreBatchCommitted) == 1
  assert metrics_fixture.samples(registry, metric.BatchCommit) == 2
  // Each batch has a lone submitter and two queued runs. Only the failed
  // batch retries both runs, and the inline write is never a separate run.
  assert metrics_fixture.samples(registry, metric.WriterWait) == 6
  assert metrics_fixture.samples(registry, metric.WriterCallback) == 8
}

fn batch(ledger: store.Store, parent: Int) -> Result(Nil, String) {
  let written = process.new_subject()
  let done = process.new_subject()
  // Queue both from the writer itself so neither can run before both arrive.
  let assert Ok(Nil) =
    store.writing(ledger, fn(_) {
      store.query_then(
        ledger,
        fn(_) {
          store_fixture.write(ledger, "INSERT INTO links(parent) VALUES(?1)", [
            sqlight.int(parent),
          ])
        },
        process.send(written, _),
      )
      store.query_then(ledger, fn(_) { Nil }, process.send(done, _))
      Ok(Nil)
    })
  let assert Ok(result) = process.receive(written, 10_000)
  let assert Ok(Nil) = process.receive(done, 10_000)
  result
}

pub fn only_admitted_pool_requests_report_a_reader_or_capture_wait_test() -> Nil {
  let path = scratch.database()
  use <- albedo_protect.finally(after: fn() { scratch.remove_database(path) })
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  use <- albedo_protect.finally(after: fn() {
    assert store.close(ledger) == Ok(Nil)
  })
  use registry <- metrics_fixture.record()
  let assert Ok(Nil) = store.reading(ledger, fn(_) { Ok(Nil) })
  store.snapshot(ledger, fn(_) { Nil })
  assert metrics_fixture.samples(registry, metric.ReaderWait) == 2
  assert metrics_fixture.samples(registry, metric.CaptureWait) == 0
  assert store.capture_snapshot(ledger, option.is_some)
  assert store.close(ledger) == Ok(Nil)
  let assert Error(_) = store.reading(ledger, fn(_) { Ok(Nil) })
  let assert Error(_) = store.writing(ledger, fn(_) { Ok(Nil) })
  assert metrics_fixture.samples(registry, metric.ReaderWait) == 2
  assert metrics_fixture.samples(registry, metric.CaptureWait) == 1
  assert metrics_fixture.samples(registry, metric.WriterWait) == 0
}
