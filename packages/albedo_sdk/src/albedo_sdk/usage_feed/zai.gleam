import albedo_sdk/usage_feed.{type Limit, type Report, Limit}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/bool
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const url = "https://api.z.ai/api/monitor/usage/quota/limit"

pub fn fetch(data: Object, key: String, http: Http) -> Result(Report, String) {
  let headers = [
    #("Authorization", key),
    #("Accept", "application/json"),
    #("User-Agent", "OpenCode-Status-Plugin/1.0"),
  ]
  use body <- result.try(reading.response(
    http("GET", url, headers, None),
    "usage",
  ))
  let code = fields.number(body, "code")
  use <- bool.lazy_guard(
    fields.read(body, "success", decode.bool) == Some(False)
      || option.unwrap(code, 200.0) != 200.0,
    fn() {
      let status = option.then(code, fields.integer) |> option.unwrap(0)
      Error(
        fields.text(body, "msg")
        |> option.unwrap("Z.ai returned code " <> int.to_string(status)),
      )
    },
  )
  let quota = fields.nested(body, "data")
  let plan =
    fields.trimmed(quota, "level")
    |> option.map(fields.lowercase)
    |> option.map(fields.title)
  let limits =
    fields.items(quota, "limits")
    |> list.filter_map(fields.object)
    |> list.map(window)
  Ok(reading.report(data, plan, limits))
}

fn window(item: Object) -> Limit {
  let kind = fields.value(item, "type")
  let base = case kind {
    "" -> "limit"
    _ -> fields.lowercase(kind)
  }
  let unit = fields.number(item, "unit")
  let count = fields.number(item, "number")
  let period = option.then(unit, fields.integer)
  let length = option.then(count, fields.integer)
  let id = case period, length {
    Some(u), Some(n) ->
      base <> ":" <> int.to_string(u) <> ":" <> int.to_string(n)
    _, _ -> base
  }
  let label = case kind {
    "TOKENS_LIMIT" -> "Tokens"
    "CREDIT_LIMIT" -> "Credits"
    "TIME_LIMIT" -> "MCP requests"
    _ -> fields.title(base)
  }
  let reset =
    fields.number(item, "nextResetTime")
    |> option.then(fields.epoch(_, 100_000_000_000.0))
  let limit = reading.limit(id, label, percentage(item), reset)
  case period, length {
    Some(3), Some(n) if n > 0 ->
      reading.window(limit, int.to_string(n) <> "h", n * 3600)
    Some(6), Some(n) if n > 0 ->
      reading.window(limit, int.to_string(n * 7) <> "d", n * 604_800)
    Some(6), None -> reading.window(limit, "7d", 604_800)
    // A calendar month has no fixed duration in seconds.
    Some(5), Some(1) -> Limit(..limit, window_label: Some("Monthly"))
    _, _ -> limit
  }
}

// The API's "usage" is the allowance. "number" is the length of
// the period and cannot serve as the denominator for a usage ratio.
fn percentage(item: Object) -> Option(Float) {
  case fields.number(item, "percentage"), fields.number(item, "usage") {
    Some(percent), _ -> Some(percent)
    None, Some(total) if total >. 0.0 ->
      case fields.number(item, "currentValue") {
        Some(used) -> reading.percent(used, total)
        None -> {
          use remaining <- option.then(fields.number(item, "remaining"))
          use free <- option.map(reading.percent(remaining, total))
          100.0 -. free
        }
      }
    _, _ -> None
  }
}
