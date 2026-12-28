//// Single-request feeds for OpenCode Go and DeepSeek.

import albedo_sdk/usage_feed.{type Report, Limit}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

pub fn deepseek(
  data: Object,
  token: String,
  http: Http,
) -> Result(Report, String) {
  let headers = [
    #("Authorization", "Bearer " <> token),
    #("Accept", "application/json"),
  ]
  let response =
    http("GET", "https://api.deepseek.com/user/balance", headers, None)
  use body <- result.try(reading.response(response, "usage"))
  // The quota store tracks windows, not monetary balances. Require the
  // balance record before identifying this as a pay-as-you-go plan.
  use _ <- result.try(
    fields.items(body, "balance_infos")
    |> list.first
    |> result.try(fields.object)
    |> result.replace_error("response missing balance_infos"),
  )
  Ok(reading.report(data, Some("Pay-as-you-go"), []))
}

pub fn opencode(
  data: Object,
  token: String,
  http: Http,
) -> Result(Report, String) {
  let headers = [
    #("Authorization", "Bearer " <> token),
    #("Accept", "application/json"),
    #("User-Agent", "OpenCode-Status-Plugin/1.0"),
  ]
  let response =
    http("GET", "https://opencode.ai/zen/go/v1/usage", headers, None)
  use body <- result.try(reading.response(response, "usage"))
  let usage = fields.nested(body, "usage")
  let limits =
    list.filter_map(
      [
        #("rolling", "Session", "5h", 18_000),
        #("weekly", "Weekly", "7d", 604_800),
        #("monthly", "Monthly", "30d", 2_592_000),
      ],
      fn(definition) {
        let #(key, label, duration, seconds) = definition
        use item <- result.try(fields.child(usage, key))
        let reset =
          fields.text(item, "resetsAt") |> option.then(fields.timestamp)
        let limit =
          reading.limit(key, label, fields.number(item, "percent"), reset)
          |> reading.window(duration, seconds)
        case fields.lowercase(fields.value(item, "status")) {
          "rate-limited" | "exhausted" ->
            Ok(Limit(..limit, status: "exhausted"))
          _ -> Ok(limit)
        }
      },
    )
  Ok(reading.report(data, Some("Go"), limits))
}
