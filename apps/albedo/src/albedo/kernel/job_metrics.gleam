//// Job outcomes as reported when the driver releases a tracked group.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode

/// Count only a confirmation that actually removed a tracked group. Replays
/// and failed spawns can send the same frame without releasing anything.
@internal
pub fn removed(
  before: Dict(String, a),
  after: Dict(String, a),
  frame: Dynamic,
) -> Nil {
  use <- bool.guard(
    !metrics.enabled() || dict.size(after) >= dict.size(before),
    Nil,
  )
  metrics.count(release(frame))
}

/// A timed-out process can still have an exit status from cleanup. Don't
/// infer a normal exit from a missing or malformed timeout flag.
fn release(frame: Dynamic) -> metric.Counter {
  case
    decode.run(frame, decode.at(["timed_out"], decode.bool)),
    decode.run(frame, decode.at(["exit_code"], decode.int))
  {
    Ok(True), _ -> metric.JobTimeout
    Ok(False), Ok(0) -> metric.JobZero
    Ok(False), Ok(_) -> metric.JobNonzero
    _, _ -> metric.JobUnknown
  }
}
