//// Property and contract tests for `albedo_sdk/http_api` route matching,
//// dispatch ordering, Accept negotiation, query/body validation, pagination
//// cursors, and ETag response helpers.

import albedo_clock
import albedo_property
import albedo_sdk/http_api.{
  AnyRepresentation, ContinuationExpired, ContinuationInvalid, EmptyBody,
  Failure, JsonBody, JsonRepresentation, Lit, Matched, Param, RawBody, Rest,
  Route,
}
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist
import qcheck

fn make_request(method: http.Method) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(method)
  |> request.set_body(<<>>)
}

fn body_text(resp: response.Response(mist.ResponseData)) -> String {
  case resp.body {
    mist.Bytes(tree) ->
      tree
      |> bytes_tree.to_bit_array
      |> bit_array.to_string
      |> result.unwrap("")
    _ -> ""
  }
}

fn format_quality(thousandths: Int) -> String {
  let whole = thousandths / 1000
  let frac = thousandths % 1000
  let padded = case frac {
    _ if frac < 10 -> "00" <> int.to_string(frac)
    _ if frac < 100 -> "0" <> int.to_string(frac)
    _ -> int.to_string(frac)
  }
  int.to_string(whole) <> "." <> padded
}

fn expired_page_token(
  secret: String,
  binding: String,
  state: String,
) -> String {
  let payload =
    json.object([
      #("binding", json.string(binding)),
      #("expires", json.int(albedo_clock.system_ms() - 1000)),
      #("state", json.string(state)),
    ])
    |> json.to_string
  let encoded =
    bit_array.from_string(payload)
    |> bit_array.base64_url_encode(False)
  let signature =
    crypto.hmac(
      bit_array.from_string(encoded),
      crypto.Sha256,
      bit_array.from_string(secret),
    )
    |> bit_array.base64_url_encode(False)
  encoded <> "." <> signature
}

pub fn match_segments_captures_params_and_tail_rest_test() -> Nil {
  let ident_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple2(ident_gen, qcheck.list_from(ident_gen))
  albedo_property.run(40, gen, fn(input) {
    let #(item_id, tail) = input
    let path = ["items", item_id, ..tail]
    assert http_api.match_segments([Lit("items"), Param, Rest], path)
      == Some([item_id, string.join(tail, "/")])
    assert http_api.match_segments([Lit("items"), Param], ["items", item_id])
      == Some([item_id])
    assert http_api.match_segments([Lit("other"), Param, Rest], path) == None
    assert http_api.match_segments([Lit("items"), Param], path)
      == case tail {
        [] -> Some([item_id])
        _ -> None
      }
    assert http_api.match_segments([Rest, Lit("end")], ["a", "end"]) == None
    Nil
  })
}

pub fn dispatch_orders_404_and_405_before_validation_and_deduplicates_allow_test() -> Nil {
  let ident_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple2(ident_gen, qcheck.bool())
  albedo_property.run(30, gen, fn(input) {
    let #(segment, custom_method) = input
    let panic_handle = fn(_, _, _) { panic as "handler should not run" }
    let routes = [
      Route(
        http.Get,
        [Lit("things"), Param],
        JsonRepresentation,
        http_api.Query(["ok"]),
        EmptyBody,
        panic_handle,
      ),
      Route(
        http.Post,
        [Lit("things"), Param],
        JsonRepresentation,
        http_api.Query([]),
        JsonBody,
        panic_handle,
      ),
      Route(
        http.Get,
        [Lit("things"), Param],
        JsonRepresentation,
        http_api.Query([]),
        EmptyBody,
        panic_handle,
      ),
    ]
    let bad_req =
      make_request(http.Delete)
      |> request.set_header("accept", "text/xml")
      |> request.set_query([#("unknown", "1")])
      |> request.set_body(<<"{not-json">>)

    let not_found =
      http_api.dispatch(routes, Nil, ["missing", segment], bad_req)
    assert not_found.status == 404
    assert string.contains(body_text(not_found), "not_found")

    let method_not_allowed =
      http_api.dispatch(routes, Nil, ["things", segment], bad_req)
    assert method_not_allowed.status == 405
    assert response.get_header(method_not_allowed, "allow") == Ok("GET, POST")

    case custom_method {
      True -> {
        let custom =
          http_api.method_not_allowed(
            [http.Get, http.Other("purge")],
            "blocked",
          )
        assert custom.status == 405
        assert response.get_header(custom, "allow") == Ok("GET, PURGE")
      }
      False -> Nil
    }
    Nil
  })
}

pub fn dispatch_validates_representation_query_and_body_test() -> Nil {
  let ident_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple2(ident_gen, qcheck.bounded_int(1, 100))
  albedo_property.run(30, gen, fn(input) {
    let #(item_id, count) = input
    let routes = [
      Route(
        http.Get,
        [Lit("items"), Param],
        JsonRepresentation,
        http_api.Query(["limit"]),
        EmptyBody,
        fn(_, _, matched) {
          let assert Matched(params: [id], query: query, body: None) = matched
          assert id == item_id
          // The query reaches the handler as validated, so the reply names
          // it for the request to compare.
          Ok(http_api.reply(
            200,
            json.object([
              #(
                "query",
                json.array(query, fn(pair) {
                  json.string(pair.0 <> "=" <> pair.1)
                }),
              ),
            ]),
          ))
        },
      ),
      Route(
        http.Post,
        [Lit("items"), Param],
        JsonRepresentation,
        http_api.Query([]),
        JsonBody,
        fn(_, _, matched) {
          let assert Some(raw) = matched.body
          use n <- result.try(http_api.body_from(
            raw,
            ["count"],
            decode.at(["count"], decode.int),
          ))
          Ok(http_api.reply(200, json.int(n)))
        },
      ),
      Route(
        http.Patch,
        [Lit("items"), Param],
        JsonRepresentation,
        http_api.Query([]),
        JsonBody,
        fn(_, _, matched) {
          let assert Some(_) = matched.body
          Ok(http_api.reply(200, json.bool(True)))
        },
      ),
      Route(
        http.Put,
        [Lit("items"), Param],
        AnyRepresentation,
        http_api.Query([]),
        RawBody,
        fn(_, req, matched) {
          assert matched.body == None
          Ok(http_api.reply(200, json.int(bit_array.byte_size(req.body))))
        },
      ),
    ]

    let json_req =
      make_request(http.Get)
      |> request.set_header(
        "accept",
        "text/event-stream;q=0.5, application/json",
      )
      |> request.set_query([#("limit", int.to_string(count))])
    let json_resp = http_api.dispatch(routes, Nil, ["items", item_id], json_req)
    assert json_resp.status == 200
    assert body_text(json_resp)
      == "{\"query\":[\"limit=" <> int.to_string(count) <> "\"]}"

    let json_refused =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Get)
          |> request.set_header("accept", "text/event-stream"),
      )
    assert json_refused.status == 406

    let bad_query =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Get) |> request.set_query([#("bogus", "1")]),
      )
    assert bad_query.status == 400

    let post_body = json.object([#("count", json.int(count))]) |> json.to_string
    let post_resp =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Post)
          |> request.set_header("content-type", "application/json")
          |> request.set_body(bit_array.from_string(post_body)),
      )
    assert post_resp.status == 200
    assert body_text(post_resp) == int.to_string(count)

    let wrong_patch_ct =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Patch)
          |> request.set_header("content-type", "application/json")
          |> request.set_body(<<"{}">>),
      )
    assert wrong_patch_ct.status == 415

    let ok_patch =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Patch)
          |> request.set_header("content-type", "application/merge-patch+json")
          |> request.set_body(<<"{}">>),
      )
    assert ok_patch.status == 200

    let bad_empty =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Get)
          |> request.set_header("content-type", "application/json")
          |> request.set_body(<<"{\"extra\":1}">>),
      )
    assert bad_empty.status == 400

    let raw_resp =
      http_api.dispatch(
        routes,
        Nil,
        ["items", item_id],
        make_request(http.Put)
          |> request.set_header("accept", "image/png")
          |> request.set_body(<<0, 255, 1>>),
      )
    assert raw_resp.status == 200
    assert body_text(raw_resp) == "3"
    Nil
  })
}

pub fn accepts_json_respects_media_type_preferences_test() -> Nil {
  albedo_property.run(40, qcheck.bounded_int(1, 1000), fn(thousandths) {
    let q = format_quality(thousandths)
    let both =
      make_request(http.Get)
      |> request.set_header(
        "accept",
        "text/event-stream, application/json;q=" <> q,
      )
    assert http_api.accepts_json(both) == Ok(Nil)

    let sse_only =
      make_request(http.Get)
      |> request.set_header("accept", "text/event-stream")
    let assert Error(Failure(406, _, _)) = http_api.accepts_json(sse_only)

    let json_zero =
      make_request(http.Get)
      |> request.set_header("accept", "*/*, application/json;q=0")
    let assert Error(Failure(406, _, _)) = http_api.accepts_json(json_zero)

    assert http_api.accepts_json(make_request(http.Get)) == Ok(Nil)
    let assert Error(Failure(406, _, _)) =
      http_api.accepts_json(
        make_request(http.Get) |> request.set_header("accept", ""),
      )

    let malformed =
      make_request(http.Get)
      |> request.set_header("accept", "not-a-media-range")
    let assert Error(Failure(406, _, _)) = http_api.accepts_json(malformed)
    Nil
  })
}

pub fn limit_parameter_enforces_range_while_integer_parameter_allows_zero_test() -> Nil {
  let gen =
    qcheck.tuple4(
      qcheck.bounded_int(1, 500),
      qcheck.bounded_int(1, 500),
      qcheck.bounded_int(-20, 0),
      qcheck.bounded_int(1, 50),
    )
  albedo_property.run(40, gen, fn(input) {
    let #(maximum, raw_default, non_positive, extra) = input
    let default = int.min(raw_default, maximum)
    assert http_api.limit_parameter([], default, maximum) == Ok(default)

    let in_range = int.min(extra, maximum)
    assert http_api.limit_parameter(
        [#("limit", int.to_string(in_range))],
        default,
        maximum,
      )
      == Ok(in_range)

    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.limit_parameter(
        [#("limit", int.to_string(non_positive))],
        default,
        maximum,
      )
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.limit_parameter(
        [#("limit", int.to_string(maximum + extra))],
        default,
        maximum,
      )
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.limit_parameter([#("limit", "abc")], default, maximum)

    assert http_api.integer_parameter([#("tail", "0")], "tail", 10, maximum)
      == Ok(0)
    Nil
  })
}

pub fn page_cursor_validates_binding_secret_and_expiry_test() -> Nil {
  let token_part =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple4(token_part, token_part, token_part, token_part)
  albedo_property.run(30, gen, fn(input) {
    let #(secret, binding, extra, state) = input
    assert http_api.page_cursor(secret, [], binding) == Ok(None)

    let valid = http_api.page_token(secret, binding, state)
    assert http_api.page_cursor(secret, [#("next", valid)], binding)
      == Ok(Some(state))

    let wrong_binding =
      http_api.page_cursor(
        secret,
        [#("next", valid)],
        binding <> "-x-" <> extra,
      )
    assert wrong_binding == Error(http_api.page_failure(ContinuationInvalid))

    let wrong_secret =
      http_api.page_cursor(
        secret <> "-x-" <> extra,
        [#("next", valid)],
        binding,
      )
    assert wrong_secret == Error(http_api.page_failure(ContinuationInvalid))

    let tampered =
      http_api.page_cursor(secret, [#("next", valid <> "a")], binding)
    assert tampered == Error(http_api.page_failure(ContinuationInvalid))

    let expired = expired_page_token(secret, binding, state)
    assert http_api.page_cursor(secret, [#("next", expired)], binding)
      == Error(http_api.page_failure(ContinuationExpired))
    Nil
  })
}

pub fn strict_json_bytes_and_body_from_reject_unknown_bad_and_duplicate_fields_test() -> Nil {
  let safe_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple2(safe_gen, qcheck.bounded_int(0, 10_000))
  albedo_property.run(40, gen, fn(input) {
    let #(name, count) = input
    let decoder = {
      use decoded_name <- decode.field("name", decode.string)
      use decoded_count <- decode.field("count", decode.int)
      decode.success(#(decoded_name, decoded_count))
    }

    let ok_json =
      json.object([#("name", json.string(name)), #("count", json.int(count))])
      |> json.to_string
      |> bit_array.from_string
    let assert Ok(raw) = http_api.strict_json_bytes(ok_json)
    assert http_api.body_from(raw, ["name", "count"], decoder)
      == Ok(#(name, count))

    let extra_json =
      json.object([
        #("name", json.string(name)),
        #("count", json.int(count)),
        #("extra", json.bool(True)),
      ])
      |> json.to_string
      |> bit_array.from_string
    let assert Ok(raw_extra) = http_api.strict_json_bytes(extra_json)
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.body_from(raw_extra, ["name", "count"], decoder)

    let bad_type =
      json.object([#("name", json.string(name)), #("count", json.string("bad"))])
      |> json.to_string
      |> bit_array.from_string
    let assert Ok(raw_bad) = http_api.strict_json_bytes(bad_type)
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.body_from(raw_bad, ["name", "count"], decoder)

    let duplicate =
      bit_array.from_string(
        "{\"name\":\"" <> name <> "\",\"name\":\"dup\",\"count\":1}",
      )
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.strict_json_bytes(duplicate)
    Nil
  })
}

pub fn etag_helpers_format_key_and_attach_headers_test() -> Nil {
  let ident_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen =
    qcheck.tuple4(
      ident_gen,
      ident_gen,
      qcheck.bounded_int(1, 10_000),
      ident_gen,
    )
  albedo_property.run(40, gen, fn(input) {
    let #(namespace, id, revision, payload) = input
    let etag = http_api.revision_etag_key(namespace, id, revision)
    assert etag
      == "\""
      <> namespace
      <> "-"
      <> id
      <> "-"
      <> int.to_string(revision)
      <> "\""

    let replied = http_api.reply_with_etag(200, etag, json.string(payload))
    assert replied.status == 200
    assert response.get_header(replied, "etag") == Ok(etag)
    assert body_text(replied) == json.to_string(json.string(payload))

    let location = "/api/" <> namespace <> "/" <> id
    let created =
      http_api.created_with_etag(location, etag, json.string(payload))
    assert created.status == 201
    assert response.get_header(created, "etag") == Ok(etag)
    assert response.get_header(created, "location") == Ok(location)
    Nil
  })
}

/// A trailing `Rest` matches the path that stops before it too, but the
/// pattern that ends there names that resource, so its methods alone decide
/// `405` and `Allow`.
pub fn an_exact_route_outranks_a_rest_that_matches_nothing_test() -> Nil {
  let ident_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  albedo_property.run(30, qcheck.tuple2(ident_gen, ident_gen), fn(input) {
    let #(prefix, tail) = input
    let panic_handle = fn(_, _, _) { panic as "handler should not run" }
    let route = fn(method, path) {
      Route(
        method,
        path,
        JsonRepresentation,
        http_api.Query([]),
        EmptyBody,
        panic_handle,
      )
    }
    let routes = [
      route(http.Post, [Lit(prefix), Rest]),
      route(http.Get, [Lit(prefix)]),
    ]
    let refused = fn(path) {
      let reply =
        http_api.dispatch(routes, Nil, path, make_request(http.Delete))
      #(reply.status, response.get_header(reply, "allow"))
    }
    assert refused([prefix]) == #(405, Ok("GET"))
    assert refused([prefix, tail]) == #(405, Ok("POST"))
  })
}

/// The scheme of `Authorization: Bearer <token>` compares without case and
/// one or more spaces follow it (RFC 9110 section 11.1); the token compares
/// exactly. Found by e2e/scenarios/clients/events_test.py, where `bearer <token>` was refused.
pub fn bearer_reads_any_scheme_case_and_spacing_test() -> Nil {
  let token =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen =
    qcheck.tuple3(
      token,
      qcheck.fixed_length_list_from(qcheck.bool(), 6),
      qcheck.bounded_int(1, 3),
    )
  albedo_property.run(60, gen, fn(input) {
    let #(token, upper, spaces) = input
    let scheme =
      list.map2(string.to_graphemes("bearer"), upper, fn(letter, upper) {
        case upper {
          True -> string.uppercase(letter)
          False -> letter
        }
      })
      |> string.concat
    let with = fn(value) {
      make_request(http.Get) |> request.set_header("authorization", value)
    }
    assert http_api.bearer(with(scheme <> string.repeat(" ", spaces) <> token))
      == Ok(token)
    assert http_api.bearer(with(token)) == Error(Nil)
    assert http_api.bearer(with("Basic " <> token)) == Error(Nil)
    assert http_api.bearer(with(scheme <> "x " <> token)) == Error(Nil)
  })
  assert http_api.bearer(make_request(http.Get)) == Error(Nil)
  assert http_api.bearer(
      make_request(http.Get) |> request.set_header("authorization", "Bearer"),
    )
    == Error(Nil)
}

pub fn a_lowercase_bearer_scheme_authenticates_test() -> Nil {
  let req =
    make_request(http.Get)
    |> request.set_header("authorization", "bearer 5256c3dd")
  assert http_api.bearer(req) == Ok("5256c3dd")
}
