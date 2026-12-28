//// Ordinary credential and service HTTP calls under albedo's network policy.
//// Streaming stays with its protocol owner.
////
//// Each call sends through `albedo_http/buffered` with
//// `network_context.connection_options`: the calling process's route and
//// albedo's trusted roots. Redirects are not followed so credential-bearing
//// requests never forward secrets or bodies to a redirected target. This
//// module words failures for albedo's callers; requests, bodies, responses
//// and timeouts are the package's types.

import albedo_bytes
import albedo_clock
import albedo_http/buffered.{type Body, type Response, type Timeouts}
import albedo_sdk/network_context
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A form body with every byte outside the unreserved set of RFC 3986
/// percent-encoded in upper case, including the sub-delimiters that
/// `uri.query_to_string` leaves as they are.
pub fn form_encode(fields: List(#(String, String))) -> String {
  fields
  |> list.map(fn(field) { quote(field.0) <> "=" <> quote(field.1) })
  |> string.join("&")
}

@external(erlang, "uri_string", "quote")
fn quote(text: String) -> String

/// GET a buffered response as `#(status, body)` without following redirects,
/// including non-2xx statuses. Transport failures return an error string.
pub fn get(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  buffered("GET", url, headers, None, timeouts, False)
}

/// GET a buffered response without following redirects. Non-2xx statuses
/// remain responses; transport failures return error strings.
pub fn get_no_redirect(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  buffered("GET", url, headers, None, timeouts, False)
}

/// Serialize and POST JSON with application/json content type without
/// following redirects. Return status and buffered bytes even on non-2xx
/// responses. Transport and timeout failures return errors; callers validate
/// status and decode the body.
pub fn post_json(
  url: String,
  headers: List(#(String, String)),
  body: json.Json,
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  let body = buffered.Body("application/json", <<json.to_string(body):utf8>>)
  buffered("POST", url, headers, Some(body), timeouts, False)
}

/// POST URL-encoded fields with application/x-www-form-urlencoded content
/// type without following redirects. Return status and buffered bytes,
/// including non-2xx responses.
pub fn post_form(
  url: String,
  headers: List(#(String, String)),
  fields: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, BitArray), String) {
  let body =
    buffered.Body("application/x-www-form-urlencoded", <<
      form_encode(fields):utf8,
    >>)
  buffered("POST", url, headers, Some(body), timeouts, False)
}

/// GET a buffered response as `#(status, headers, body)` without following
/// redirects, including non-2xx statuses. Timeout and transport failures
/// return errors.
pub fn get_with_headers(
  url: String,
  headers: List(#(String, String)),
  timeouts: Timeouts,
) -> Result(#(Int, List(#(String, String)), BitArray), String) {
  send("GET", url, headers, None, timeouts, False)
  |> result.map(fn(response) {
    #(response.status, response.headers, response.body)
  })
  |> result.map_error(unreachable)
}

/// Make an ordinary HTTP request without following redirects. Non-success
/// statuses remain responses. Transport errors contain the native detail,
/// printed on one line.
pub fn request(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
) -> Result(Response, String) {
  send(method, url, headers, body, timeouts, False)
  |> result.map_error(fn(error) {
    case error {
      buffered.UnsupportedMethod -> "unsupported HTTP method"
      error -> buffered.describe(error)
    }
  })
}

/// Asks again after a quick transport failure or 429/5xx, waiting 1 s then 3 s.
/// A slow failure is final: callers can hold a lock others give up on after 20 s.
pub fn retrying(
  ask: fn() -> Result(#(Int, BitArray), String),
  wait: fn(Int) -> Nil,
) -> Result(#(Int, BitArray), String) {
  ask_again(ask, wait, [1000, 3000])
}

fn ask_again(
  ask: fn() -> Result(#(Int, BitArray), String),
  wait: fn(Int) -> Nil,
  waits: List(Int),
) -> Result(#(Int, BitArray), String) {
  let started = albedo_clock.monotonic_ms()
  let answer = ask()
  let quick = albedo_clock.monotonic_ms() - started < 4000
  let passing = case answer {
    Error(_) -> True
    Ok(#(status, _)) -> status == 429 || status >= 500
  }
  case waits {
    [delay, ..rest] if quick && passing -> {
      wait(delay)
      ask_again(ask, wait, rest)
    }
    _ -> answer
  }
}

/// Format a failed status with at most the first 2 KiB of response bytes.
/// Ill-formed UTF-8 bytes or a cut inside a multibyte character are replaced
/// with U+FFFD.
pub fn failure(what: String, status: Int, body: BitArray) -> String {
  what
  <> " failed ("
  <> int.to_string(status)
  <> "): "
  <> albedo_bytes.utf8_lossy_prefix(body, 2048)
}

/// A buffered response without its headers, or the transport failure as
/// `could not reach endpoint: REASON`.
fn buffered(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
  follow: Bool,
) -> Result(#(Int, BitArray), String) {
  send(method, url, headers, body, timeouts, follow)
  |> result.map(fn(response) { #(response.status, response.body) })
  |> result.map_error(unreachable)
}

fn send(
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(Body),
  timeouts: Timeouts,
  follow: Bool,
) -> Result(Response, buffered.Error) {
  buffered.send(
    network_context.connection_options(),
    method,
    url,
    headers,
    body,
    timeouts,
    follow_redirects: follow,
  )
}

fn unreachable(error: buffered.Error) -> String {
  "could not reach endpoint: " <> buffered.describe(error)
}
