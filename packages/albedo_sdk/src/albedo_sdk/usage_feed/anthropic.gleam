import albedo_sdk/usage_feed.{type Limit, type Report, Limit, Report}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/dict
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const base = "https://api.anthropic.com/api/oauth/"

pub fn fetch(
  data: Object,
  access: String,
  http: Http,
) -> Result(Report, String) {
  let headers = [
    #("Authorization", "Bearer " <> access),
    #("anthropic-beta", "oauth-2025-04-20"),
    #("User-Agent", "prime-agent"),
  ]
  let usage = http("GET", base <> "usage", headers, None)
  let profile = http("GET", base <> "profile", headers, None)
  use body <- result.try(reading.response(usage, "usage"))
  let profile = fields.parse(profile.1) |> result.unwrap(dict.new())
  let org = fields.nested(profile, "organization")
  let account = fields.nested(profile, "account")
  let plan =
    fields.trimmed(org, "seat_tier")
    |> option.or(fields.trimmed(org, "rate_limit_tier"))
  let email =
    fields.trimmed(account, "email")
    |> option.map(fields.lowercase)
    |> option.or(fields.trimmed(data, "email"))
  let id =
    fields.trimmed(data, "accountId")
    |> option.or(fields.trimmed(account, "uuid"))
  let limits =
    fields.items(body, "limits")
    |> list.filter_map(fields.object)
    |> list.map(window)
  Ok(Report(
    id,
    email,
    plan,
    list.append(limits, extra(fields.nested(body, "extra_usage"))),
    None,
  ))
}

fn extra(data: Object) -> List(Limit) {
  case fields.read(data, "is_enabled", decode.bool) {
    Some(True) -> {
      let percent = case
        fields.number(data, "monthly_limit"),
        fields.number(data, "used_credits")
      {
        Some(total), Some(used) if total != 0.0 -> reading.percent(used, total)
        _, _ -> None
      }
      [reading.limit("extra_usage", "Extra usage", percent, None)]
    }
    _ -> []
  }
}

fn window(item: Object) -> Limit {
  let kind = fields.text(item, "kind") |> option.unwrap("unknown")
  let reset = fields.text(item, "resets_at") |> option.then(fields.timestamp)
  let limit =
    reading.limit(kind, "", fields.number(item, "percent"), reset)
    |> describe(kind)
  let status = case limit.status, fields.value(item, "severity") {
    "ok", "critical" -> "warning"
    _, _ -> limit.status
  }
  Limit(
    ..limit,
    scope: option.or(fields.trimmed(item, "scope"), limit.scope),
    status:,
  )
}

fn scope(name: String) -> Option(String) {
  case name {
    "" | "all" -> None
    _ -> Some(name)
  }
}

fn describe(limit: Limit, kind: String) -> Limit {
  case kind == "session" || string.ends_with(kind, "_session") {
    True -> {
      let name = case kind {
        "session" -> ""
        _ -> string.remove_suffix(kind, "_session")
      }
      reading.window(
        Limit(..limit, label: "Session", scope: scope(name)),
        "5h",
        18_000,
      )
    }
    False ->
      case kind {
        "weekly" | "weekly_all" ->
          reading.window(Limit(..limit, label: "Weekly"), "7d", 604_800)
        "weekly_" <> name ->
          reading.window(
            Limit(
              ..limit,
              label: "Weekly (" <> fields.title(name) <> ")",
              scope: scope(name),
            ),
            "7d",
            604_800,
          )
        "daily_" <> name ->
          reading.window(
            Limit(
              ..limit,
              label: "Daily (" <> fields.title(name) <> ")",
              scope: scope(name),
            ),
            "24h",
            86_400,
          )
        _ -> Limit(..limit, label: fields.title(kind))
      }
  }
}
