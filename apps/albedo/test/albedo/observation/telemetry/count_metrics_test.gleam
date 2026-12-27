//// Catch skips reported as slow or failed exchanges: only the SDK exercises
//// both the endpoint memo and the real transport against a controlled peer.

import albedo/observation/metrics_fixture
import albedo/support/sdk_peer
import albedo/telemetry/metric
import albedo_model as types
import albedo_model/refusal
import albedo_sdk/token_count
import gleam/json

pub fn counts_returned_exchanges_but_does_not_time_memo_skips_test() -> Nil {
  use registry <- metrics_fixture.record()
  use base <- sdk_peer.with_responses("ALBEDO_COUNT_METRICS_FIXTURE", [
    #("/missing", 404, "{}"),
    #("/method", 405, "{}"),
    #("/zero", 200, "{\"input_tokens\":0}"),
    #("/invalid", 200, "{}"),
  ])
  let assert Error(types.Refused(..)) = ask(base <> "/missing")
  let assert Error(types.Refused(..)) = ask(base <> "/method")
  assert metrics_fixture.value(registry, metric.CountSkipped) == 0
  assert metrics_fixture.samples(registry, metric.CountExchange) == 2

  let assert Error(types.Unsupported(_)) = ask(base <> "/missing")
  let assert Error(types.Unsupported(_)) = ask(base <> "/method")
  assert metrics_fixture.value(registry, metric.CountSkipped) == 2
  assert metrics_fixture.value(registry, metric.CountRefused) == 2
  assert metrics_fixture.samples(registry, metric.CountExchange) == 2

  assert ask(base <> "/zero") == Ok(0)
  assert metrics_fixture.value(registry, metric.CountAnswered) == 1
  let assert Error(types.InvalidEvent(_)) = ask(base <> "/invalid")
  assert metrics_fixture.value(registry, metric.CountInvalid) == 1

  use reset <- sdk_peer.with_unreachable()
  let assert Error(types.ConnectionError(_)) = ask(reset)
  assert metrics_fixture.value(registry, metric.CountTransportError) == 1
  assert metrics_fixture.samples(registry, metric.CountExchange) == 5
}

fn ask(url: String) -> Result(Int, types.Error) {
  token_count.ask(
    token_count.Endpoint(
      url,
      [],
      ["input_tokens"],
      refusal.openai,
      token_count.NotFound,
    ),
    json.object([]),
  )
}
