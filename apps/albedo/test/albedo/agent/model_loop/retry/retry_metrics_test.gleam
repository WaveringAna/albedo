//// Only the running loop can distinguish a failed attempt from a retry that
//// passed publication and from one that reached the provider after a stop.

import albedo/agent/model_loop/loop
import albedo/agent/model_loop/responding_test
import albedo/observation/events as view
import albedo/observation/metrics_fixture
import albedo/records/turn
import albedo/telemetry/metric
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/option.{None, Some}

pub fn failed_attempts_and_interrupted_retry_decisions_are_distinct_test() -> Nil {
  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let plugin =
    extension.Extension(
      "fixture",
      "scripted errors",
      [],
      [],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  // Identical status and text: only one of these refusals is retryable.
  let limited = types.RateLimited(types.RateLimit(None, None, None))
  use state <- responding_test.with_replies(
    [
      Error(types.Cancelled),
      Error(types.Refused(limited, Some(503), "busy")),
      Error(types.Timeout(types.AwaitingFirstEvent, 1000)),
      Error(types.Timeout(types.Streaming, 1000)),
      Error(types.Timeout(types.Connecting, 1000)),
      Error(types.Refused(types.Unavailable, Some(503), "busy")),
    ],
    plugin,
  )
  let history = [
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
  let stopped = turn.latch()
  let publish = fn(event) {
    case event {
      // Wake the first two waits immediately. Only the last stop prevents
      // the next attempt from publishing ProviderStarted.
      view.Retry(attempt: 3, ..) -> turn.cancel_call(process.self(), stopped)
      view.Retry(..) -> turn.cancel_call(process.self(), turn.latch())
      _ -> Nil
    }
    event != view.ProviderStarted || !turn.raised(stopped)
  }
  let run = fn(protocol) {
    let upstream = extension.Upstream(..state.upstream, protocol:)
    loop.run(loop.Loop(..state, upstream:, publish:), "run-1", history, 0)
  }
  let assert Error(loop.ProviderFailed(types.Cancelled, _)) =
    run(types.Responses)
  let assert Error(loop.ProviderFailed(
    types.Refused(types.RateLimited(_), ..),
    _,
  )) = run(types.Responses)
  assert count(metric.AttemptOther(types.Responses)) == 0
  assert count(metric.AttemptRateLimit(types.Responses)) == 1
  assert count(metric.AttemptRateLimit(types.ChatCompletions)) == 0
  assert count(metric.RetryUnavailable) == 0

  // Only the first accepted timeout can spend a retry.
  let assert Error(loop.ProviderFailed(types.Timeout(types.Streaming, _), _)) =
    run(types.Responses)
  assert count(metric.AttemptTimeout(types.Responses)) == 2
  assert count(metric.AttemptTimeout(types.ChatCompletions)) == 0
  assert count(metric.RetryAcceptedTimeout) == 1

  let assert Error(loop.ProviderFailed(types.Cancelled, _)) =
    run(types.ChatCompletions)
  assert count(metric.AttemptTimeout(types.Responses)) == 2
  assert count(metric.AttemptTimeout(types.ChatCompletions)) == 1
  assert count(metric.AttemptServer(types.Responses)) == 0
  assert count(metric.AttemptServer(types.ChatCompletions)) == 1
  assert count(metric.RetryTimeout) == 1
  assert count(metric.RetryUnavailable) == 1
  assert count(metric.RetryInterrupted) == 3
  assert count(metric.RetryStarted) == 2
}
