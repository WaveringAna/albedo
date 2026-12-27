//// A retry notice need not lead to another stream, and an unavailable or
//// broken count need not lead to a whole-request estimate. Only the running
//// loop applies the publication gate and the protected provider callback.

import albedo/agent/model_loop/loop
import albedo/agent/model_loop/measured
import albedo/agent/model_loop/responding_test
import albedo/observation/events as view
import albedo/observation/metrics_fixture
import albedo/records/turn
import albedo/telemetry/metric
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/option.{None, Some}

fn history() -> List(transcript.Entry) {
  [
    transcript.Entry(
      types.User("start"),
      Some(1),
      None,
      None,
      Some(transcript.SourceRef("s", 1)),
      None,
      True,
    ),
  ]
}

fn plugin(observed: process.Subject(size.Total)) -> extension.Extension {
  let strategy =
    compaction.Strategy(
      "fixture",
      fn(_, rows) { Ok(compaction.View(rows, None, False, 0)) },
      fn(context, rows) {
        process.send(observed, context.sizing.request(rows))
        Error("fold failed after sizing")
      },
      False,
      compaction.no_horizon,
    )
  extension.Extension(
    "fixture",
    "sizes once per forced fold",
    [],
    [extension.CompactionPlugin(strategy)],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn two_backoffs_but_only_one_retry_reaches_stream_test() -> Nil {
  use registry <- metrics_fixture.record()
  // The first loop leaves only a note. Resuming prepares again, but the
  // attempt number carries over; an empty stream needs no new preparation.
  use state <- responding_test.with_replies(
    [Error(types.Looped), Error(types.UnexpectedEnd)],
    plugin(process.new_subject()),
  )
  let stopped = turn.latch()
  let publish = fn(event) {
    case event {
      // Wake the first wait immediately. Cancel the second for real: even
      // though the loop published Retry, the next start must be refused.
      view.Retry(attempt: 2, ..) ->
        turn.cancel_call(process.self(), turn.latch())
      view.Retry(..) -> turn.cancel_call(process.self(), stopped)
      _ -> Nil
    }
    event != view.ProviderStarted || !turn.raised(stopped)
  }
  let assert Error(loop.ProviderFailed(types.Cancelled, _)) =
    loop.run(loop.Loop(..state, publish:), "run-1", history(), 0)
  assert metrics_fixture.samples(registry, metric.Preparation) == 2
  assert metrics_fixture.value(registry, metric.RetryLooped) == 1
  assert metrics_fixture.value(registry, metric.RetryUnexpectedEnd) == 1
  assert metrics_fixture.samples(registry, metric.RetryBackoff) == 2
  assert metrics_fixture.value(registry, metric.RetryStarted) == 1
}

pub fn failed_forced_preparations_record_count_and_fallback_independently_test() -> Nil {
  use registry <- metrics_fixture.record()
  let observed = process.new_subject()
  use state <- responding_test.with_replies([], plugin(observed))
  let measure = fn(count, prior) {
    let upstream = extension.Upstream(..state.upstream, count:)
    let reported =
      measured.of_reply(Some(types.Usage(40, 2, None, None, None, None, None)), [
        types.User(prior),
      ])
    let assert Error(_) =
      loop.compact(loop.Loop(..state, upstream:, reported:), history())
    let assert Ok(total) = process.receive(observed, 0)
    #(total.counted, total.measured)
  }
  assert measure(None, "start") == #(False, 42)
  assert measure(Some(fn(_) { Ok(0) }), "start") == #(True, 0)
  assert measure(Some(fn(_) { Error(types.Cancelled) }), "changed")
    == #(False, 0)
  assert measure(Some(fn(_) { panic as "bad encoder" }), "start") == #(False, 42)
  assert metrics_fixture.samples(registry, metric.Preparation) == 4
  assert metrics_fixture.samples(registry, metric.Sizing) == 4
  assert metrics_fixture.samples(registry, metric.CountCallback) == 3
  assert metrics_fixture.value(registry, metric.CountUnavailable) == 1
  assert metrics_fixture.value(registry, metric.CountSucceeded) == 1
  assert metrics_fixture.value(registry, metric.CountFailed) == 1
  assert metrics_fixture.value(registry, metric.CountRaised) == 1
  assert metrics_fixture.value(registry, metric.SizeContinued) == 2
  assert metrics_fixture.value(registry, metric.SizeCounted) == 1
  assert metrics_fixture.value(registry, metric.SizeEstimated) == 1
}
