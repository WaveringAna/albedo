//// Only a real store with a pinned snapshot can show whether a successful
//// PASSIVE query is mistaken for a full backfill. Close forces one attempt
//// without a timer: all commits precede the checkpointer's first data_version.

import albedo/observation/metrics_fixture
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/telemetry/metric
import albedo_protect
import albedo_sdk/observation
import albedo_sdk/store
import albedo_sqlite
import albedo_sqlite/checkpoint
import sqlight

pub fn a_pinned_reader_leaves_frames_until_the_next_checkpoint_test() -> Nil {
  let path = scratch.database()
  use <- albedo_protect.finally(after: fn() { scratch.remove_database(path) })
  let assert Ok(reader) = sqlight.open(path)
  use <- albedo_protect.finally(after: fn() {
    assert albedo_sqlite.close(reader) == Ok(Nil)
  })
  // Each user_version change writes only page one. Pin the first frame,
  // then add two more so remaining differs from checkpointed.
  let assert Ok(Nil) =
    albedo_sqlite.exec(
      "PRAGMA journal_mode=WAL; PRAGMA user_version=1; BEGIN; PRAGMA user_version;",
      on: reader,
    )
  let assert Ok(writer) = sqlight.open(path)
  use <- albedo_protect.finally(after: fn() {
    assert albedo_sqlite.close(writer) == Ok(Nil)
  })
  let assert Ok(Nil) =
    albedo_sqlite.exec(
      "PRAGMA user_version=2; PRAGMA user_version=3;",
      on: writer,
    )
  let assert Ok(first) = store_fixture.start(path, core_store.tables())
  // The observer can arrive after the checkpointer starts.
  use registry <- metrics_fixture.record()
  assert store.close(first) == Ok(Nil)
  assert metrics_fixture.value(registry, metric.CheckpointPartial) == 1
  assert metrics_fixture.value(registry, metric.CheckpointFull) == 0
  assert metrics_fixture.gauge(registry, metric.CheckpointFrames) == 3
  assert metrics_fixture.gauge(registry, metric.CheckpointRemaining) == 2
  assert metrics_fixture.gauge(registry, metric.CheckpointTimestamp) > 0

  let assert Ok(Nil) = albedo_sqlite.exec("COMMIT", on: reader)
  let assert Ok(second) = store_fixture.start(path, core_store.tables())
  assert store.close(second) == Ok(Nil)
  assert metrics_fixture.value(registry, metric.CheckpointFull) == 1
  assert metrics_fixture.gauge(registry, metric.CheckpointFrames) == 3
  assert metrics_fixture.gauge(registry, metric.CheckpointRemaining) == 0

  // SQLite reports -1/-1 without a WAL. Equal sentinels must not count as
  // another full checkpoint or leave the previous sample looking current.
  let assert Ok(memory) =
    checkpoint.start_observed(":memory:", "", observation.checkpoint)
  assert checkpoint.close(memory) == Ok(Nil)
  assert metrics_fixture.value(registry, metric.CheckpointFull) == 1
  assert metrics_fixture.value(registry, metric.CheckpointUnknown) == 1
  assert metrics_fixture.gauge(registry, metric.CheckpointTimestamp) == 0
  assert metrics_fixture.samples(registry, metric.Checkpoint) == 3
}
