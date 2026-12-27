//// Detect phantom hops and per-attempt exhaustion counts. The SDK pool tests
//// exercise retry policy but cannot see the host's exported series.

import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import albedo_model as types
import albedo_sdk/rotation
import gleam/option.{None, Some}

pub fn counts_dispatched_hops_separately_from_waits_and_terminal_refusals_test() -> Nil {
  use registry <- metrics_fixture.record()
  let limited =
    types.Refused(
      types.RateLimited(types.RateLimit(None, None, None)),
      None,
      "",
    )
  let rejected = types.Refused(types.CredentialRejected, None, "")
  let unrelated = types.Refused(types.ModelUnavailable, Some(429), "")
  let pool =
    rotation.Pool(
      current: fn() { Ok(1) },
      mark: fn(_, _) { Some(rotation.Marked(types.Lasting, True)) },
      same: fn(a, b) { a == b },
      stream: fn(account, _, _) {
        case account {
          0 -> Error(limited)
          _ -> Error(unrelated)
        }
      },
      reject: fn(_) { Nil },
      succeeded: fn(_) { Nil },
    )
  assert request(pool) == Error(unrelated)
  assert metrics_fixture.value(registry, metric.RotationRateLimited) == 1
  assert metrics_fixture.value(registry, metric.RotationHop) == 1
  assert metrics_fixture.value(registry, metric.RotationExhausted) == 0

  // A mark promising room is not a hop if selection returns the same credential.
  assert request(rotation.Pool(..pool, current: fn() { Ok(0) }))
    == Error(limited)
  assert metrics_fixture.value(registry, metric.RotationHop) == 1
  assert metrics_fixture.value(registry, metric.RotationExhausted) == 1

  let invalid = rotation.Pool(..pool, stream: fn(_, _, _) { Error(rejected) })
  assert request(invalid) == Error(rejected)
  assert metrics_fixture.value(registry, metric.RotationCredentialRejected) == 2
  assert metrics_fixture.value(registry, metric.RotationHop) == 2
  assert metrics_fixture.value(registry, metric.RotationExhausted) == 2

  let cooling = rotation.Pool(..pool, mark: fn(_, _) { None })
  assert request(cooling) == Error(unrelated)
  assert metrics_fixture.value(registry, metric.RotationWait) == 1
  assert metrics_fixture.value(registry, metric.RotationHop) == 2
  assert metrics_fixture.value(registry, metric.RotationExhausted) == 2

  let unavailable =
    rotation.Pool(..cooling, current: fn() { Error("no credential") })
  assert request(unavailable) == Error(limited)
  assert metrics_fixture.value(registry, metric.RotationWait) == 2
  assert metrics_fixture.value(registry, metric.RotationRateLimited) == 4
  assert metrics_fixture.value(registry, metric.RotationHop) == 2
  assert metrics_fixture.value(registry, metric.RotationExhausted) == 3
}

fn request(pool: rotation.Pool(Int)) -> Result(types.Turn, types.Error) {
  rotation.stream(
    pool,
    0,
    types.Request("model", None, [], [], None, types.defaults),
    fn(_) { types.Continue },
    rotation.Budget(8, 0, fn(_) { Nil }, False),
    fn(_) { Nil },
  )
}
