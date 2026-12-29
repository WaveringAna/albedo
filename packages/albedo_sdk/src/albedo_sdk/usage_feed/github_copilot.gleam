//// GitHub Copilot seat quota. The host sends the reader's GitHub OAuth
//// token to `GET /copilot_internal/user`; GitHub answers with monthly
//// snapshots per category, and each reported snapshot becomes a limit.
////
//// A metered snapshot carries an entitlement (a count, sometimes a
//// numeric string) and a fractional remainder, so its percentage derives
//// from those amounts. A token-billing seat may still name an allowance
//// in credits. An organization-pool seat names none: every snapshot is
//// unlimited with no denominator, and the only figure is the credit count
//// already drawn. Those limits report no percentage and carry the count
//// in `used_text`, which the panes show in its place.
////
//// An exhausted organization pool keeps `unlimited: true` and
//// `percent_remaining: 100` while requests are refused; only
//// `has_quota: false` says so, and there the limit reports fully used.
////
//// Premium interactions always reports. Chat and completions report only
//// where GitHub meters them; on most seats they are unlimited and name
//// no use. The reset comes from a snapshot's positive `quota_reset_at`
//// epoch, else the seat's `quota_reset_date_utc`, else its bare
//// `quota_reset_date` or a snapshot's `reset_date`, read as the UTC
//// midnight that starts the day. A calendar month has no fixed window
//// length in seconds, so none is claimed.

import albedo_sdk/usage_feed.{type Limit, type Report, Limit, Report}
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const default_base = "https://api.github.com"

const snapshots = [
  #("premium_interactions", "Premium interactions"),
  #("chat", "Chat"),
  #("completions", "Completions"),
]

pub fn fetch(
  data: Object,
  access: String,
  http: Http,
) -> Result(Report, String) {
  // The extension names the GitHub API host it already polls for
  // entitlement (its COPILOT_GITHUB_API override), so a daemon pointed
  // at a local stub polls the stub here too. The request mirrors the
  // extension's GitHub headers: token auth, editor identity, and the
  // API version GitHub answers /copilot_internal/user under.
  let base = fields.trimmed(data, "githubApi") |> option.unwrap(default_base)
  let headers = [
    #("authorization", "token " <> access),
    #("accept", "application/json"),
    #("user-agent", "GitHubCopilotChat/0.30.0"),
    #("editor-version", "vscode/1.104.1"),
    #("editor-plugin-version", "copilot-chat/0.30.0"),
    #("copilot-integration-id", "vscode-chat"),
    #("x-github-api-version", "2025-04-01"),
  ]
  use body <- result.try(reading.response(
    http("GET", base <> "/copilot_internal/user", headers, None),
    "usage",
  ))
  let plan = fields.trimmed(body, "copilot_plan")
  let account =
    fields.trimmed(data, "accountId")
    |> option.or(fields.trimmed(body, "login"))
  let email = fields.trimmed(data, "email")
  let snaps = fields.nested(body, "quota_snapshots")
  let limits =
    list.filter_map(snapshots, fn(pair) {
      let #(key, label) = pair
      use snap <- result.try(fields.child(snaps, key))
      limit(body, key, label, snap)
    })
  Ok(Report(account, email, plan, limits, None))
}

fn limit(
  body: Object,
  key: String,
  label: String,
  snap: Object,
) -> Result(Limit, Nil) {
  let entitlement = fields.number(snap, "entitlement")
  let reset = reset(body, snap)
  case classify(key, snap, entitlement) {
    Skip -> Error(Nil)
    Blocked ->
      Ok(Limit(
        key,
        label,
        Some(100.0),
        None,
        None,
        reset,
        None,
        "exhausted",
        None,
      ))
    Metered ->
      Ok(reading.limit(key, label, used_percent(snap, entitlement), reset))
    Credits -> Ok(credit_limit(key, label, snap, reset))
  }
}

type Kind {
  Skip
  Blocked
  Metered
  Credits
}

// One reading of a snapshot decides whether it reports, and as what:
// premium interactions always reports; chat and completions report only
// where GitHub meters them. An exhausted org pool (unlimited, no quota,
// no allowance) reports fully used whatever its percent claims.
fn classify(key: String, snap: Object, entitlement: Option(Float)) -> Kind {
  let unlimited = fields.read(snap, "unlimited", decode.bool) == Some(True)
  let blocked =
    fields.read(snap, "has_quota", decode.bool) == Some(False)
    && unlimited
    && !is_metered(entitlement)
  case key == "premium_interactions", unlimited, is_metered(entitlement) {
    _, _, _ if blocked -> Blocked
    True, _, True -> Metered
    True, _, False -> Credits
    False, True, _ -> Skip
    False, _, True -> Metered
    False, _, False -> Skip
  }
}

fn is_metered(entitlement: Option(Float)) -> Bool {
  option.unwrap(entitlement, 0.0) >. 0.0
}

fn used_percent(snap: Object, entitlement: Option(Float)) -> Option(Float) {
  use total <- option.then(entitlement)
  let remaining =
    option.or(
      fields.number(snap, "quota_remaining"),
      fields.number(snap, "remaining"),
    )
  case remaining {
    Some(left) -> reading.percent(total -. left, total)
    None ->
      fields.number(snap, "percent_remaining")
      |> option.map(fn(left) { 100.0 -. left })
  }
}

fn credit_limit(
  key: String,
  label: String,
  snap: Object,
  reset: Option(Int),
) -> Limit {
  let text = credit_text(snap)
  let limit = reading.limit(key, label, None, reset)
  case text {
    Some(_) -> Limit(..limit, status: "ok", used_text: text)
    None -> limit
  }
}

fn credit_text(snap: Object) -> Option(String) {
  use used <- option.then(fields.number(snap, "credits_used"))
  use count <- option.then(fields.rounded(used))
  case count == 1 {
    True -> Some("1 credit used")
    False -> Some(int.to_string(count) <> " credits used")
  }
}

fn reset(body: Object, snap: Object) -> Option(Int) {
  snap_epoch(snap)
  |> option.or(date_reset(body))
  |> option.or(snap_date(snap))
}

fn snap_epoch(snap: Object) -> Option(Int) {
  use epoch <- option.then(fields.number(snap, "quota_reset_at"))
  case epoch >. 0.0 {
    True -> fields.epoch(epoch, 100_000_000_000.0)
    False -> None
  }
}

fn date_reset(body: Object) -> Option(Int) {
  fields.text(body, "quota_reset_date_utc")
  |> option.then(timestamp_or_date)
  |> option.or(
    fields.text(body, "quota_reset_date") |> option.then(timestamp_or_date),
  )
}

fn snap_date(snap: Object) -> Option(Int) {
  fields.text(snap, "reset_date") |> option.then(timestamp_or_date)
}

fn timestamp_or_date(raw: String) -> Option(Int) {
  case fields.timestamp(raw) {
    Some(ms) -> Some(ms)
    None -> fields.timestamp(raw <> "T00:00:00Z")
  }
}
