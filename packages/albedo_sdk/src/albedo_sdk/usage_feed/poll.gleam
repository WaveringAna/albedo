//// One account poll. Providers use the caller's route and clock, and
//// return provider errors as report data so the poller records and backs
//// off from them just as it does from an HTTP failure.

import albedo_process/atomic
import albedo_sdk/usage_feed.{type Report, Report}
import albedo_sdk/usage_feed/alibaba
import albedo_sdk/usage_feed/anthropic
import albedo_sdk/usage_feed/codex
import albedo_sdk/usage_feed/fields
import albedo_sdk/usage_feed/github_copilot
import albedo_sdk/usage_feed/hyper
import albedo_sdk/usage_feed/reading.{type Http}
import albedo_sdk/usage_feed/subscriptions
import albedo_sdk/usage_feed/zai
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn fetch(
  provider: String,
  credential: json.Json,
  now_ms: Int,
) -> Result(Report, String) {
  fetch_with(
    provider,
    credential,
    now_ms,
    usage_feed.http_request,
    alibaba.bailian,
  )
}

// One budget covers the credential and every response in this poll.
// An oversized optional response must fail the poll before account healing.
const max_input_bytes = 8_388_608

const too_large = "quota input exceeds 8 MiB"

@internal
pub fn fetch_with(
  provider: String,
  credential: json.Json,
  now_ms: Int,
  http: Http,
  bailian: fn(alibaba.Site) -> #(Int, String),
) -> Result(Report, String) {
  let encoded = json.to_string(credential)
  let remaining = atomic.new(1)
  let available = max_input_bytes - string.code_unit_size(encoded)
  use <- bool.guard(available <= 0, Error(too_large))
  atomic.put(remaining, 1, available)
  let send = fn(method, url, headers, body) {
    bounded(remaining, fn() { http(method, url, headers, body) })
  }
  let read_plan = fn(site) { bounded(remaining, fn() { bailian(site) }) }
  let report = query(provider, encoded, now_ms, send, read_plan)
  use <- bool.guard(atomic.get(remaining, 1) <= 0, Error(too_large))
  case report {
    Ok(value) -> Ok(value)
    Error(message) -> Ok(Report(None, None, None, [], Some(message)))
  }
}

fn bounded(
  remaining: atomic.Atomic,
  request: fn() -> #(Int, String),
) -> #(Int, String) {
  use <- bool.guard(atomic.get(remaining, 1) <= 0, #(0, ""))
  let response = request()
  use <- bool.guard(
    atomic.sub_get(remaining, 1, string.code_unit_size(response.1)) <= 0,
    #(0, ""),
  )
  response
}

fn query(
  provider: String,
  credential: String,
  now_ms: Int,
  http: Http,
  bailian: fn(alibaba.Site) -> #(Int, String),
) -> Result(Report, String) {
  use data <- result.try(
    json.parse(credential, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error("invalid credential JSON"),
  )
  let kind = fields.value(data, "kind")
  let token = case kind {
    "oauth" -> fields.value(data, "access")
    _ -> fields.value(data, "apiKey")
  }
  case provider, kind {
    "anthropic", "oauth" -> anthropic.fetch(data, token, http)
    "github-copilot", "oauth" -> github_copilot.fetch(data, token, http)
    "openai-codex", "oauth" -> codex.fetch(data, token, now_ms, http)
    "deepseek", "apiKey" -> subscriptions.deepseek(data, token, http)
    "zai", "apiKey" -> zai.fetch(data, token, http)
    "opencode-go", "oauth" | "opencode-go", "apiKey" ->
      subscriptions.opencode(data, token, http)
    "hyper", "oauth" | "hyper", "apiKey" ->
      hyper.fetch(data, token, now_ms, http)
    "alibaba", _ -> alibaba.fetch(data, http, bailian)
    "anthropic", _ | "openai-codex", _ | "github-copilot", _ ->
      Error(provider <> " needs an OAuth account")
    "deepseek", _ | "zai", _ -> Error(provider <> " needs an apiKey credential")
    "opencode-go", _ | "hyper", _ ->
      Error(provider <> " needs an apiKey or OAuth credential")
    _, _ -> Error("unknown provider")
  }
}
