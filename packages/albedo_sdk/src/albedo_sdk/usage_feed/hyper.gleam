import albedo_sdk/usage_feed.{type Limit, type Report, Limit, Report}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/bool
import gleam/dict
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const teams = "https://hyper.charm.land/v1/teams"

pub fn fetch(
  data: Object,
  token: String,
  now: Int,
  http: Http,
) -> Result(Report, String) {
  let headers = [#("Authorization", "Bearer " <> token)]
  let get = fn(url) { http("GET", url, headers, None) }
  use body <- result.try(reading.response(get(teams), "teams"))
  let account = fields.trimmed(data, "accountId")
  let email = fields.trimmed(data, "email")
  // Some responses already carry billing data, without a team lookup.
  use <- bool.lazy_guard(
    dict.has_key(body, "plan") || dict.has_key(body, "balances"),
    fn() { Ok(billing(body, account, email, now)) },
  )
  use id <- result.try(team(body, account))
  let base = teams <> "/" <> id
  let response = get(base <> "/billing")
  let members = get(base <> "/members")
  use details <- result.try(reading.response(response, "teams"))
  Ok(billing(
    details,
    option.or(account, Some(id)),
    option.or(member(members), email),
    now,
  ))
}

fn team(body: Object, account: Option(String)) -> Result(String, String) {
  let items = fields.items(body, "items")
  use first <- result.try(
    list.first(items) |> result.replace_error("no hyper teams found"),
  )
  let selected =
    items
    |> list.filter_map(fields.object)
    |> list.find(fn(item) {
      account != None && fields.text(item, "id") == account
    })
    |> result.lazy_or(fn() { fields.object(first) })
  case result.map(selected, fields.value(_, "id")) {
    Ok(id) if id != "" -> Ok(id)
    _ -> Error("invalid team in hyper response")
  }
}

fn member(reply: #(Int, String)) -> Option(String) {
  use body <- option.then(
    reading.response(reply, "members") |> option.from_result,
  )
  use first <- option.then(
    fields.items(body, "items")
    |> list.first
    |> result.try(fields.object)
    |> option.from_result,
  )
  fields.trimmed(first, "email")
}

fn billing(
  body: Object,
  account: Option(String),
  email: Option(String),
  now: Int,
) -> Report {
  let plan = fields.nested(body, "plan")
  let name =
    fields.text(plan, "name")
    |> option.unwrap(fields.value(plan, "type"))
    |> fields.trim
  let tier = case name {
    "" -> None
    _ -> Some(fields.lowercase(name))
  }
  let remaining =
    fields.nested(body, "balances")
    |> fields.nested("plan")
    |> fields.number("hypercredits")
  let used = usage(fields.number(plan, "hypercredits"), remaining)
  let refresh = fields.nested(body, "hypercredit_refresh")
  let reset = fields.text(refresh, "next_at") |> option.then(fields.timestamp)
  let last = fields.text(refresh, "last_at") |> option.then(fields.timestamp)
  let limit =
    reading.limit("hypercredits", "Primary", used, reset) |> period(last, now)
  let limit = case fields.value(body, "status") {
    "active" -> limit
    _ -> Limit(..limit, status: "unknown")
  }
  Report(account, email, tier, [limit], None)
}

fn usage(credits: Option(Float), remaining: Option(Float)) -> Option(Float) {
  case credits, remaining {
    _, Some(left) if left <=. 0.0 -> Some(100.0)
    Some(total), Some(left) if total >. 0.0 && left >=. total -> Some(0.0)
    Some(total), Some(left) if total >. 0.0 ->
      Some(reading.tenths({ total -. left } /. total))
    _, _ -> None
  }
}

fn period(limit: Limit, last: Option(Int), now: Int) -> Limit {
  case limit.resets_at, last {
    Some(reset), Some(start) -> {
      let seconds = float.round(int.to_float(reset - start) /. 1000.0)
      use <- bool.guard(seconds <= 0, limit)
      let label = case reading.duration(int.to_float(seconds)) {
        Some("1d window") -> Some("24h window")
        label -> label
      }
      Limit(..limit, window_label: label, window_seconds: Some(seconds))
    }
    Some(reset), None -> {
      // A countdown gives a display label but no measured period.
      let seconds = int.max(1, float.round(int.to_float(reset - now) /. 1000.0))
      Limit(..limit, window_label: reading.duration(int.to_float(seconds)))
    }
    None, _ -> limit
  }
}
