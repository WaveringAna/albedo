import albedo_bytes
import albedo_json
import albedo_sdk/usage_feed.{type Limit, type Report, Limit, Report}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const url = "https://chatgpt.com/backend-api/wham/usage"

pub fn fetch(
  data: Object,
  access: String,
  now: Int,
  http: Http,
) -> Result(Report, String) {
  let claims = token_claims(access) |> result.unwrap(dict.new())
  let account =
    nonempty(data, "accountId")
    |> option.or(fields.text(
      fields.nested(claims, "https://api.openai.com/auth"),
      "chatgpt_account_id",
    ))
  let email =
    nonempty(data, "email")
    |> option.or(
      fields.trimmed(
        fields.nested(claims, "https://api.openai.com/profile"),
        "email",
      )
      |> option.map(fields.lowercase),
    )
  let headers = [
    #("Authorization", "Bearer " <> access),
    #("User-Agent", "prime-agent"),
  ]
  let headers = case account {
    Some(id) if id != "" -> list.append(headers, [#("ChatGPT-Account-Id", id)])
    _ -> headers
  }
  use body <- result.try(reading.response(
    http("GET", url, headers, None),
    "usage",
  ))
  let additional =
    fields.items(body, "additional_rate_limits")
    |> list.filter_map(fields.object)
    |> list.flat_map(fn(entry) {
      let feature = fields.text(entry, "metered_feature")
      let name = fields.text(entry, "limit_name")
      let scope = option.or(name, feature)
      let key = option.or(feature, name) |> option.unwrap("additional")
      windows(
        entry,
        now,
        key <> ".",
        option.unwrap(scope, "Additional") <> " · ",
        scope,
      )
    })
  let limits = list.append(windows(body, now, "", "", None), additional)
  Ok(Report(account, email, fields.text(body, "plan_type"), limits, None))
}

fn nonempty(data: Object, key: String) -> Option(String) {
  case fields.value(data, key) {
    "" -> None
    value -> Some(value)
  }
}

// Only account metadata is read here. Sign-in and renewal belong to Codex.
fn token_claims(access: String) -> Result(Object, Nil) {
  case string.split(access, ".") {
    [_, payload, _, ..] -> {
      use bytes <- result.try(albedo_bytes.base64_url_decode(payload))
      use raw <- result.try(
        albedo_json.decode(bytes) |> result.replace_error(Nil),
      )
      fields.object(raw)
    }
    _ -> Error(Nil)
  }
}

fn windows(
  data: Object,
  now: Int,
  prefix: String,
  label: String,
  scope: Option(String),
) -> List(Limit) {
  let rate = fields.nested(data, "rate_limit")
  list.filter_map(
    [#("primary", "Primary"), #("secondary", "Secondary")],
    fn(pair) {
      use item <- result.try(fields.child(rate, pair.0 <> "_window"))
      let limit =
        reading.limit(
          prefix <> pair.0,
          label <> pair.1,
          fields.number(item, "used_percent"),
          reset(item, now),
        )
      let seconds = fields.number(item, "limit_window_seconds")
      Ok(
        Limit(
          ..limit,
          scope:,
          window_label: option.then(seconds, reading.duration),
          window_seconds: option.then(seconds, rounded_seconds),
        ),
      )
    },
  )
}

fn rounded_seconds(seconds: Float) -> Option(Int) {
  case seconds {
    n if n >. 0.0 -> fields.rounded(n)
    _ -> None
  }
}

fn reset(item: Object, now: Int) -> Option(Int) {
  case fields.number(item, "reset_at") {
    Some(value) -> fields.epoch(value, 1_000_000_000_000.0)
    None -> {
      use after <- option.then(fields.number(item, "reset_after_seconds"))
      use ms <- option.then(fields.milliseconds(after))
      Some(now + ms)
    }
  }
}
