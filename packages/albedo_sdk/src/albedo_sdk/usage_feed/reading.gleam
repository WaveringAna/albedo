//// Shared quota semantics. Percentages are clamped for storage, with
//// provider-specific status overrides applied by the individual feeds.

import albedo_protect
import albedo_sdk/usage_feed.{type Limit, type Report, Limit, Report}
import albedo_sdk/usage_feed/fields.{type Object}
import gleam/float
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Http =
  fn(String, String, List(#(String, String)), Option(String)) -> #(Int, String)

pub fn response(
  reply: #(Int, String),
  subject: String,
) -> Result(Object, String) {
  case reply {
    #(200, body) ->
      fields.parse(body) |> result.replace_error(subject <> " body is not JSON")
    #(status, _) -> Error("HTTP " <> int.to_string(status))
  }
}

pub fn report(
  credential: Object,
  plan: Option(String),
  limits: List(Limit),
) -> Report {
  Report(
    fields.text(credential, "accountId"),
    fields.text(credential, "email"),
    plan,
    limits,
    None,
  )
}

pub fn limit(
  id: String,
  label: String,
  used: Option(Float),
  reset: Option(Int),
) -> Limit {
  let status = case used {
    None -> "unknown"
    Some(percent) if percent >=. 100.0 -> "exhausted"
    Some(percent) if percent >=. 90.0 -> "warning"
    Some(_) -> "ok"
  }
  Limit(
    id,
    label,
    option.map(used, float.clamp(_, 0.0, 100.0)),
    None,
    None,
    reset,
    None,
    status,
    None,
  )
}

pub fn window(limit: Limit, label: String, seconds: Int) -> Limit {
  Limit(
    ..limit,
    window_label: Some(label <> " window"),
    window_seconds: Some(seconds),
  )
}

pub fn duration(seconds: Float) -> Option(String) {
  case seconds {
    n if n >=. 86_400.0 -> {
      use days <- option.then(fields.rounded(n /. 86_400.0))
      Some(int.to_string(days) <> "d window")
    }
    n if n >. 0.0 ->
      Some(int.to_string(int.max(1, float.round(n /. 3600.0))) <> "h window")
    _ -> None
  }
}

// The BEAM raises on floating-point overflow. A malformed credit ratio
// should lose its percentage without crashing the account poll.
pub fn percent(used: Float, total: Float) -> Option(Float) {
  albedo_protect.rescue(fn() { used /. total *. 100.0 }) |> option.from_result
}

pub fn tenths(fraction: Float) -> Float {
  int.to_float(float.round(float.clamp(fraction, 0.0, 1.0) *. 1000.0)) /. 10.0
}
