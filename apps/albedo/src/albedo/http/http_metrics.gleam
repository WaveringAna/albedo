//// The metrics listener has no access to the daemon router or its bearer.

import albedo/observation/metrics
import albedo_sdk/http_api
import gleam/bool
import gleam/bytes_tree
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import mist

pub type Config {
  Config(port: Int, token: String)
}

pub fn configuration(
  port: String,
  token: String,
  daemon_token: String,
) -> Result(Option(Config), String) {
  use <- bool.guard(port == "" && token == "", Ok(None))
  case int.parse(port) {
    Ok(number) if number > 0 && number <= 65_535 -> {
      let size = string.code_unit_size(token)
      case
        size >= 32
        && size <= 256
        && token != daemon_token
        && valid_token(<<token:utf8>>)
      {
        True -> Ok(Some(Config(number, token)))
        False ->
          Error(
            "ALBEDO_METRICS_TOKEN must be a distinct 32-256 character URL-safe token",
          )
      }
    }
    _ -> Error("ALBEDO_METRICS_PORT must be between 1 and 65535")
  }
}

fn valid_token(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<c, rest:bytes>> -> token_character(c) && valid_token(rest)
    _ -> False
  }
}

fn token_character(c: Int) -> Bool {
  c >= 48
  && c <= 57
  || c >= 65
  && c <= 90
  || c >= 97
  && c <= 122
  || c == 45
  || c == 95
}

pub fn route(
  config: Config,
  registry: metrics.Registry,
  req: request.Request(a),
) -> response.Response(mist.ResponseData) {
  let host = request.get_header(req, "host")
  let port = int.to_string(config.port)
  use <- bool.guard(
    host != Ok("127.0.0.1:" <> port)
      && host != Ok("localhost:" <> port)
      || request.get_header(req, "origin") != Error(Nil),
    reply(403, ""),
  )
  use <- bool.guard(req.path != "/metrics", reply(404, ""))
  use <- bool.guard(
    req.method != http.Get,
    reply(405, "") |> response.set_header("allow", "GET"),
  )
  use <- bool.guard(
    http_api.bearer(req) != Ok(config.token),
    reply(401, "") |> response.set_header("www-authenticate", "Bearer"),
  )
  case metrics.collect(registry) {
    Ok(text) -> reply(200, text)
    Error(Nil) -> reply(503, "")
  }
}

fn reply(status: Int, body: String) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header(
    "content-type",
    "text/plain; version=0.0.4; charset=utf-8",
  )
  |> response.set_header("cache-control", "no-store")
  |> response.set_header("connection", "close")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}
