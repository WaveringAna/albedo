//// Capacity and transport boundaries of the multiplexed /events socket.

import albedo/platform/refusal
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_sdk/http_api as sdk_http_api
import gleam/bool
import gleam/dict.{type Dict}
import gleam/string

const follow_limit = 64

pub fn admit(
  follows: Dict(String, a),
  key: String,
) -> Result(Nil, sdk_http_api.Failure) {
  use <- bool.guard(
    dict.has_key(follows, key) || dict.size(follows) < follow_limit,
    Ok(Nil),
  )
  metrics.count(metric.EventSocketFollowLimit)
  Error(refusal.failure(refusal.FollowLimit(follow_limit)))
}

/// Time only calls that reach Mist and return. A successful send accounts
/// for the UTF-8 payload, not wire overhead or receipt by the client.
pub fn send(
  frame: String,
  send_text: fn(String) -> Result(Nil, e),
) -> Result(Nil, Nil) {
  let bytes = string.code_unit_size(frame)
  use <- bool.lazy_guard(bytes > sdk_http_api.response_limit, fn() {
    metrics.count(metric.EventSocketOversize)
    Error(Nil)
  })
  let started = metrics.timer()
  let result = send_text(frame)
  metrics.elapsed(metric.EventSocketSend, started)
  case result {
    Ok(Nil) -> {
      metrics.count(metric.EventSocketSent)
      metrics.add(metric.EventSocketBytes, bytes)
      Ok(Nil)
    }
    Error(_) -> {
      metrics.count(metric.EventSocketSendFailed)
      Error(Nil)
    }
  }
}
