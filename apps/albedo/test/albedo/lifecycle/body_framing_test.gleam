//// Transfer-coding names are case-insensitive (RFC 9112 section 7), so a
//// client that spells `Chunked` sends a valid chunked body. The daemon
//// refused it as an unsupported transfer encoding. A field value also
//// excludes the whitespace around it, which Erlang's parser keeps.

import albedo/http/http_api
import albedo/lifecycle/server
import albedo_property
import albedo_sdk/http_api as sdk_http_api
import albedo_wire_router as router
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

fn framing(coding: String) -> Result(Option(Int), #(Int, String)) {
  server.body_length(
    [#("transfer-encoding", coding)],
    1024,
    fn(status, code, _) { #(status, code) },
  )
}

pub fn chunked_is_matched_without_case_or_surrounding_space_test() -> Nil {
  assert framing("chunked") == Ok(None)
  assert framing("Chunked") == Ok(None)
  assert framing("CHUNKED \t") == Ok(None)
  assert framing("identity") == Error(#(400, "unsupported_transfer_encoding"))
  assert framing("gzip, chunked")
    == Error(#(400, "unsupported_transfer_encoding"))
}

pub fn content_length_ignores_surrounding_space_test() -> Nil {
  let length = fn(value) {
    server.body_length([#("content-length", value)], 1024, fn(status, code, _) {
      #(status, code)
    })
  }
  assert length("2 ") == Ok(Some(2))
  assert length("+2") == Error(#(400, "invalid_request"))
}

const limit = 1000

/// A header among the ones a request carries, with its name in any case.
fn header() -> qcheck.Generator(#(String, String)) {
  let name = fn(lower: String) {
    qcheck.from_generators(qcheck.return(lower), [
      qcheck.return(string.uppercase(lower)),
      qcheck.return(string.capitalise(lower)),
    ])
  }
  let pick = fn(values: List(String)) {
    let assert [first, ..rest] = values
    qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
  }
  qcheck.from_weighted_generators(
    #(
      3,
      qcheck.tuple2(
        name("content-length"),
        pick([
          "0", "2", " 2 ", "\t10", "007", "1000", "1001", "-1", "+1", "1x", "",
          "1 000", "99999999999999999999",
        ]),
      ),
    ),
    [
      #(
        2,
        qcheck.tuple2(
          name("transfer-encoding"),
          pick([
            "chunked", "Chunked", "CHUNKED \t", "identity", "gzip, chunked",
            "chunked, chunked", "",
          ]),
        ),
      ),
      #(1, qcheck.tuple2(name("content-type"), pick(["application/json"]))),
    ],
  )
}

/// RFC 9112 section 6: a body is chunked when its one transfer coding is
/// chunked, of a decimal Content-Length otherwise, and empty without either.
/// The daemon refuses what the RFC leaves to a recipient's choice: both
/// fields together, either one twice, and any other coding.
fn reference(
  headers: List(#(String, String)),
) -> Result(Option(Int), #(Int, String)) {
  let values = fn(name) {
    list.filter_map(headers, fn(header) {
      case string.lowercase(header.0) == name {
        True -> Ok(string.trim(header.1))
        False -> Error(Nil)
      }
    })
  }
  case values("content-length"), values("transfer-encoding") {
    [], [] -> Ok(Some(0))
    [], [coding] ->
      case string.lowercase(coding) {
        "chunked" -> Ok(None)
        _ -> Error(#(400, "unsupported_transfer_encoding"))
      }
    [length], [] ->
      case
        length != ""
        && string.to_graphemes(length)
        |> list.all(fn(c) { string.contains("0123456789", c) })
      {
        False -> Error(#(400, "invalid_request"))
        True -> {
          let assert Ok(n) = int.parse(length)
          case n <= limit {
            True -> Ok(Some(n))
            False -> Error(#(413, "request_body_too_large"))
          }
        }
      }
    _, _ -> Error(#(400, "invalid_request"))
  }
}

pub fn framing_follows_rfc_9112_or_refuses_test() -> Nil {
  use headers <- albedo_property.run(
    1000,
    qcheck.generic_list(header(), qcheck.bounded_int(0, 3)),
  )
  assert server.body_length(headers, limit, fn(status, code, _) {
      #(status, code)
    })
    == reference(headers)
    as string.inspect(headers)
}

pub fn session_prompt_routes_admit_full_prompt_plus_envelope_test() -> Nil {
  assert http_api.session_body_limit
    >= sdk_http_api.response_limit + http_api.ordinary_body_limit
  list.each(
    [
      router.route("PUT", ["sessions", "sess-1"]),
      router.route("PATCH", ["sessions", "sess-1", "configuration"]),
    ],
    fn(route) {
      let route_limit = server.route_body_limit(route)
      assert route_limit == http_api.session_body_limit
      assert server.body_length(
          [#("content-length", int.to_string(80_000))],
          route_limit,
          fn(status, code, _) { #(status, code) },
        )
        == Ok(Some(80_000))
      assert server.body_length(
          [#("content-length", int.to_string(route_limit))],
          route_limit,
          fn(status, code, _) { #(status, code) },
        )
        == Ok(Some(route_limit))
      assert server.body_length(
          [#("content-length", int.to_string(route_limit + 1))],
          route_limit,
          fn(status, code, _) { #(status, code) },
        )
        == Error(#(413, "request_body_too_large"))
    },
  )
  assert server.route_body_limit(router.route("GET", ["sessions", "sess-1"]))
    == http_api.ordinary_body_limit
  assert server.route_body_limit(
      router.route("POST", [
        "sessions",
        "sess-1",
        "title-generation",
      ]),
    )
    == http_api.ordinary_body_limit
}
