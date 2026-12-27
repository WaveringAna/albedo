//// Only session_history distinguishes a reused transcript from a turn that
//// reads a tail. A store-backed opening also distinguishes an incomplete
//// read (no projection) from a valid row that cannot be replayed elsewhere.

import albedo/observation/metrics_fixture
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_rows
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/session_fixture
import albedo/session/session_state
import albedo/support/session_state_fixture
import albedo/telemetry/metric
import albedo_model as types
import albedo_protect
import albedo_sdk/store
import gleam/json
import gleam/option.{None, Some}

pub fn history_samples_count_actual_reads_and_projections_including_errors_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let ledger = runtime.ledger(host)
  let assert Ok(info) = store.reading(ledger, session_rows.read_info(_, "s"))
  let assert Ok(native) =
    types.replay_from_json(
      types.Responses,
      json.object([#("type", json.string("web_search_call"))]),
    )
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      info.id,
      [types.User("first"), types.Replay(native), types.User("next")],
      info.stage,
      Some(info.provider),
    )
  let assert Ok(snapshot) = conversation.committed_snapshot(ledger, info.id)
  let state = session_state_fixture.state("/tmp", host, info)
  let open = fn(upper, cut, held) {
    session_history.opening(
      ledger,
      info.id,
      info.provider,
      info.protocol,
      upper,
      cut,
      held,
    )
  }
  use registry <- metrics_fixture.record()
  let assert Error(_) =
    session_history.projected_entries(None, info.provider, info.protocol)
  let assert Ok(loaded) =
    session_history.ensure_history(session_state.State(..state, history: None))
  assert session_history.ensure_history(loaded) == Ok(loaded)
  assert metrics_fixture.value(registry, metric.HistoryHit) == 1
  assert metrics_fixture.samples(registry, metric.HistoryLoad) == 1
  assert metrics_fixture.samples(registry, metric.HistoryProjection) == 0

  let assert Error(_) =
    session_history.projected_entries(loaded.history, "other", info.protocol)
  assert metrics_fixture.value(registry, metric.HistoryProjectionFailed) == 1
  assert metrics_fixture.value(registry, metric.HistoryReadFailed) == 0
  let assert Error(_) = open(snapshot.upper + 1, None, None)
  assert metrics_fixture.value(registry, metric.HistoryReadFailed) == 1
  assert metrics_fixture.samples(registry, metric.HistoryProjection) == 1

  // One whole and one tail read to establish the prefix, then just the tail.
  let cut = Some(snapshot.upper)
  let assert Ok(session_history.Opening(prefix: Some(prefix), ..)) =
    open(snapshot.upper, cut, None)
  let assert Ok(_) = open(snapshot.upper, cut, Some(prefix))
  assert metrics_fixture.value(registry, metric.HistoryHit) == 1
  assert metrics_fixture.value(registry, metric.HistoryRead) == 5
  assert metrics_fixture.samples(registry, metric.HistoryLoad) == 5
  assert metrics_fixture.samples(registry, metric.HistoryProjection) == 4
  assert metrics_fixture.value(registry, metric.HistoryProjectionFailed) == 1
}
