//// Mistral's browser sign-in, as Mistral Vibe runs it: start a process on the
//// console with a PKCE challenge, wait while the person signs in, then trade
//// the exchange token and verifier for an API key. The key never expires, so
//// it is saved as a key account like a pasted one.
////
//// This module owns requests, URL validation, polling policy, PKCE, and the
//// stored credential. The SDK OAuth worker owns cancellation and input wakes.

import albedo_bytes/digest
import albedo_clock
import albedo_ext_mistral/generated/sign_in as wire
import albedo_http/buffered
import albedo_openai/catalog as model_catalog
import albedo_sdk/http
import albedo_sdk/oauth
import albedo_sdk/rotation
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

const console_url = "https://console.mistral.ai"

/// Starts a sign-in against Mistral's console.
pub fn device_start() -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  device_start_at(console_url)
}

/// Starts a sign-in against the console at `console`, so a test can serve it.
pub fn device_start_at(
  console: String,
) -> Result(
  #(
    String,
    String,
    fn(fn(String) -> Nil) -> Result(Dict(String, Dynamic), String),
  ),
  String,
) {
  let console = model_catalog.root(console)
  let api = console <> "/api"
  let verifier = verifier(crypto.strong_random_bytes(64))
  use response <- result.try(post(
    api <> "/vibe/sign-in",
    wire.encode_sign_in_request(
      wire.SignInRequest(code_challenge: challenge(verifier)),
    ),
    "Mistral sign-in",
  ))
  use started <- result.try(
    json.parse_bits(response, wire.sign_in_response_decoder())
    |> result.replace_error("Mistral sign-in returned an incomplete response."),
  )
  use <- bool.guard(
    when: !under(started.sign_in_url, console) || !under(started.poll_url, api),
    return: Error("Mistral sign-in returned an unexpected URL."),
  )
  let deadline =
    expiry_deadline(
      lenient_text(started.expires_at),
      albedo_clock.system_ms(),
      albedo_clock.monotonic_ms(),
    )
  Ok(
    #(
      started.sign_in_url,
      "Sign in with your Mistral account and return here.",
      fn(progress) {
        use token <- result.try(poll(started.poll_url, deadline, progress, 0))
        use response <- result.try(post(
          api <> "/vibe/sign-in/" <> started.process_id <> "/exchange",
          wire.encode_sign_in_exchange_request(wire.SignInExchangeRequest(
            code_verifier: verifier,
            exchange_token: token,
          )),
          "Mistral sign-in exchange",
        ))
        json.parse_bits(response, wire.sign_in_exchange_response_decoder())
        |> result.map(fn(exchanged) { credential(exchanged.api_key) })
        |> result.replace_error("Mistral sign-in returned no API key.")
      },
    ),
  )
}

const timeouts = buffered.Timeouts(request_ms: 30_000, connect_ms: 10_000)

const headers = [#("accept", "application/json"), #("user-agent", "albedo")]

fn post(
  url: String,
  body: json.Json,
  what: String,
) -> Result(BitArray, String) {
  use response <- result.try(
    http.post_json(url, headers, body, timeouts)
    |> result.replace_error(unreachable(url)),
  )
  case response {
    #(200, bytes) -> Ok(bytes)
    #(status, bytes) -> Error(http.failure(what, status, bytes))
  }
}

/// Convert the console's future wall-clock expiry to a monotonic deadline.
/// Missing, malformed, or past expiry values use the ten-minute fallback.
/// Scale the duration together with polling waits in test daemons.
pub fn expiry_deadline(
  expires: String,
  system_ms: Int,
  monotonic_ms: Int,
) -> Int {
  let duration = case albedo_clock.parse_rfc3339(expires) {
    Ok(at) if at > system_ms -> at - system_ms
    _ -> 600_000
  }
  monotonic_ms + albedo_clock.delay_ms(duration)
}

fn poll(
  url: String,
  deadline: Int,
  progress: fn(String) -> Nil,
  failures: Int,
) -> Result(String, String) {
  use <- bool.guard(
    when: albedo_clock.monotonic_ms() >= deadline,
    return: Error("Mistral sign-in expired."),
  )
  progress("Waiting for sign-in in your browser…")
  oauth.wait_for_input(3000)
  case http.get(url, headers, timeouts) {
    Ok(#(410, _)) -> Error("Mistral sign-in expired.")
    Ok(#(200, bytes)) ->
      case parse_poll_status(bytes) {
        Ok(None) -> poll(url, deadline, progress, 0)
        Ok(Some(token)) -> Ok(token)
        Error(reason) -> Error(reason)
      }
    _ if failures < 2 -> poll(url, deadline, progress, failures + 1)
    Ok(#(status, bytes)) ->
      Error(http.failure("Mistral sign-in status", status, bytes))
    Error(_) -> Error(unreachable(url))
  }
}

fn parse_poll_status(bytes: BitArray) -> Result(Option(String), String) {
  case json.parse_bits(bytes, wire.poll_status_response_decoder()) {
    Ok(status) ->
      case status.status {
        "pending" -> Ok(None)
        "completed" ->
          case lenient_text(status.exchange_token) {
            "" -> Error("Mistral sign-in returned an unknown state.")
            token -> Ok(Some(token))
          }
        "expired" -> Error("Mistral sign-in expired.")
        "denied" -> Error("Mistral sign-in was denied.")
        "error" ->
          case lenient_text(status.message) {
            "" -> Error("Mistral sign-in failed.")
            message -> Error("Mistral sign-in failed: " <> message)
          }
        _ -> Error("Mistral sign-in returned an unknown state.")
      }
    Error(_) -> Error("Mistral sign-in returned an unknown state.")
  }
}

/// The PKCE verifier for `bytes`: unpadded URL-safe base64.
pub fn verifier(bytes: BitArray) -> String {
  digest.base64_url(bytes)
}

/// The S256 PKCE challenge for `verifier`.
pub fn challenge(verifier: String) -> String {
  digest.sha256(bit_array.from_string(verifier))
  |> digest.base64_url
}

/// Whether `url` is on `base`'s origin (scheme, host and port all equal as
/// written; `uri.parse` lowercases a scheme, so it is also checked in the
/// text) and its path is `base`'s path or below it. The path is compared
/// as written, without resolving dot segments.
pub fn under(url: String, base: String) -> Bool {
  case uri.parse(url), uri.parse(base) {
    Ok(target), Ok(root) ->
      case target.scheme, target.host, root.scheme, root.host {
        Some(scheme), Some(host), Some(root_scheme), Some(root_host) ->
          scheme == root_scheme
          && string.starts_with(url, scheme <> ":")
          && string.starts_with(base, root_scheme <> ":")
          && host == root_host
          && target.port == root.port
          && {
            target.path == root.path
            || string.starts_with(target.path, root.path <> "/")
          }
        _, _, _, _ -> False
      }
    _, _ -> False
  }
}

/// A minted key has no endpoint of its own: the profile's base url applies.
pub fn credential(key: String) -> Dict(String, Dynamic) {
  dict.from_list([
    #("type", dynamic.string("key")),
    #("apiKey", dynamic.string(key)),
    #("endpoint", dynamic.string("")),
    #("label", dynamic.string("Mistral sign-in " <> rotation.key_label(key))),
  ])
}

fn lenient_text(value: Option(Dynamic)) -> String {
  value
  |> option.then(fn(raw) {
    decode.run(raw, decode.string) |> option.from_result
  })
  |> option.unwrap("")
}

fn unreachable(url: String) -> String {
  let host = uri.parse(url) |> result.map(fn(parsed) { parsed.host })
  "could not reach "
  <> case host {
    Ok(Some(host)) -> host
    _ -> ""
  }
}
