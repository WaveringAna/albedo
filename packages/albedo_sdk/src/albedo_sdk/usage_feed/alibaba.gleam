//// The Alibaba token plan is tied to the user's Bailian login. Only
//// this provider can invoke bl, with fixed arguments and no credentials.

import albedo_bytes
import albedo_http/route
import albedo_ports/subprocess
import albedo_sdk/network_context
import albedo_sdk/usage_feed.{type Limit, type Report, Report}
import albedo_sdk/usage_feed/console
import albedo_sdk/usage_feed/fields.{type Object}
import albedo_sdk/usage_feed/reading.{type Http}
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub type Site {
  Domestic
  International
}

fn region(site: Site) -> String {
  case site {
    Domestic -> "cn-beijing"
    International -> "ap-southeast-1"
  }
}

pub fn arguments(site: Site) -> List(String) {
  let console_site = case site {
    Domestic -> "domestic"
    International -> "international"
  }
  [
    "usage",
    "token-plan",
    "--console-region",
    region(site),
    "--console-site",
    console_site,
    "--output",
    "json",
  ]
}

pub fn bailian(site: Site) -> #(Int, String) {
  case network_context.current() {
    route.Direct ->
      subprocess.execute("bl", arguments(site), None, Some(15_000))
    route.Proxy(..) -> #(
      126,
      "quota commands cannot use a selected proxy route",
    )
  }
}

pub fn fetch(
  data: Object,
  http: Http,
  read_plan: fn(Site) -> #(Int, String),
) -> Result(Report, String) {
  let session = fields.nested(data, "session")
  let location = fields.trimmed(session, "region")
  let config = case fields.value(data, "kind") {
    "cli" -> fields.nested(data, "config") |> fields.trimmed("region")
    _ -> None
  }
  let site = case fields.value(data, "kind"), config, location {
    "cli", Some("cn"), _
    | "cli", Some("cn-personal"), _
    | "session", _, Some("cn" <> _)
    -> Domestic
    _, _, _ -> International
  }
  let response = read_plan(site)
  case cli(response), location {
    Ok(limits), _ ->
      Ok(Report(
        fields.trimmed(data, "accountId"),
        fields.trimmed(data, "email"),
        None,
        limits,
        None,
      ))
    Error(reason), None -> Error(reason)
    Error(_), Some(location) -> {
      use #(usage, plan) <- result.try(console.fetch(
        session,
        location,
        region(site),
        config,
        http,
      ))
      let limits = windows(usage)
      let error = case limits {
        [] -> Some("the token plan reported no windows")
        _ -> None
      }
      Ok(Report(
        fields.trimmed(plan, "instanceCode"),
        fields.trimmed(data, "email"),
        fields.trimmed(plan, "specCode"),
        limits,
        error,
      ))
    }
  }
}

fn cli(reply: #(Int, String)) -> Result(List(Limit), String) {
  case reply {
    #(0, body) | #(200, body) ->
      case
        fields.parse(body) |> result.map(console.unwrap) |> result.map(windows)
      {
        Ok([_, ..] as limits) -> Ok(limits)
        _ -> Error("the bailian CLI output carried no token-plan windows")
      }
    #(127, _) ->
      Error(
        "needs a session credential when the host runs no commands; capture a console HAR with prime-agent's scripts/capture-alibaba-session.mjs",
      )
    #(code, body) -> {
      let message = "bailian CLI failed (exit " <> int.to_string(code) <> ")"
      case detail(body) {
        None -> Error(message)
        Some(text) ->
          Error(
            message
            <> ": "
            <> albedo_bytes.utf8_lossy_prefix(bit_array.from_string(text), 160),
          )
      }
    }
  }
}

fn detail(body: String) -> option.Option(String) {
  case fields.parse(body) {
    Ok(data) -> {
      let error = fields.nested(data, "error")
      use message <- option.then(fields.trimmed(error, "message"))
      case fields.trimmed(error, "hint") {
        None -> Some(message)
        Some(hint) -> {
          Some(with_hint(message, hint))
        }
      }
    }
    Error(_) ->
      string.split(body, "\n")
      |> list.map(fields.trim)
      |> list.find(fn(line) { line != "" })
      |> result.map(fn(line) {
        albedo_bytes.utf8_lossy_prefix(bit_array.from_string(line), 120)
      })
      |> option.from_result
  }
}

fn with_hint(message: String, hint: String) -> String {
  case string.last(message) {
    Ok(".") -> message <> " " <> hint
    _ -> message <> ". " <> hint
  }
}

fn windows(data: Object) -> List(Limit) {
  list.filter_map(
    [
      #("per5Hour", "five_hour", "Session", "5h", 18_000),
      #("per1Week", "weekly", "Weekly", "7d", 604_800),
    ],
    fn(definition) {
      let #(key, id, label, duration, seconds) = definition
      use fraction <- result.try(
        fields.number(data, key <> "Percentage") |> option.to_result(Nil),
      )
      let reset =
        fields.number(data, key <> "ResetTime") |> option.then(fields.integer)
      reading.limit(id, label, reading.percent(fraction, 1.0), reset)
      |> reading.window(duration, seconds)
      |> Ok
    },
  )
}
