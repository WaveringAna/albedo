//// Property and contract tests for `albedo_sdk/http_api` route matching,
//// dispatch ordering, Accept negotiation, query/body validation, pagination
//// cursors, and ETag response helpers.

import albedo_clock
import albedo_property
import albedo_sdk/http_api.{
  ContinuationExpired, ContinuationInvalid, Failure, Routes,
}
import albedo_wire
import albedo_wire_params as params
import albedo_wire_router as router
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

pub fn route_failures_precede_accept_query_and_body_checks_test() -> Nil {
  let routes =
    Routes("schedule", fn(_, _, _, _) { panic as "unroutable request" })
  let req =
    make_request(http.Delete)
    |> request.set_header("accept", "text/xml")
    |> request.set_query([#("unknown", "1")])
    |> request.set_body(<<"{not-json">>)
  let missing = http_api.dispatch(routes, Nil, ["missing"], req)
  assert missing.status == 404
  assert string.contains(body_text(missing), "not_found")
  let refused = http_api.dispatch(routes, Nil, ["jobs"], req)
  assert refused.status == 405
  assert response.get_header(refused, "allow") == Ok("GET, POST")
  let custom = http_api.allow(["GET", "purge", "GET"], "blocked")
  assert custom.status == 405
  assert response.get_header(custom, "allow") == Ok("GET, PURGE")
}

pub fn generated_routes_preserve_captures_and_validate_the_declared_input_test() -> Nil {
  let gen = qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  albedo_property.run(30, gen, fn(id) {
    let routes =
      Routes("schedule", fn(_, _, route, matched) {
        case route {
          router.GetSchedule(job) -> {
            assert matched.body == None
            Ok(http_api.reply(200, json.string(job)))
          }
          router.ListSchedule -> {
            assert matched.query == [#("session_id", id)]
            Ok(http_api.no_content())
          }
          router.CreateSchedule -> {
            let assert Some(raw) = matched.body
            let assert Ok(title) =
              decode.run(raw, decode.at(["title"], decode.string))
            Ok(http_api.reply(201, json.string(title)))
          }
          _ -> panic as "unexpected route"
        }
      })
    let jobs = fn(req) { http_api.dispatch(routes, Nil, ["jobs"], req) }
    let read = make_request(http.Get)
    let item = http_api.dispatch(routes, Nil, ["jobs", id], read)
    assert body_text(item) == json.to_string(json.string(id))
    assert jobs(request.set_query(read, [#("session_id", id)])).status == 204
    assert jobs(request.set_query(read, [#("limit", "1"), #("limit", "2")])).status
      == 400
    assert jobs(request.set_query(read, [#("unknown", id)])).status == 400
    assert jobs(request.set_header(read, "accept", "text/event-stream")).status
      == 406
    let bytes =
      json.object([#("title", json.string(id))])
      |> json.to_string
      |> bit_array.from_string
    let create = make_request(http.Post) |> request.set_body(bytes)
    assert jobs(create).status == 415
    let valid = request.set_header(create, "content-type", "application/json")
    assert jobs(valid).status == 201
    assert jobs(request.set_method(valid, http.Get)).status == 400
    assert jobs(request.set_body(valid, <<"{not-json">>)).status == 400
  })
}

pub fn optional_json_distinguishes_an_omitted_body_from_malformed_bytes_test() -> Nil {
  let routes =
    Routes("mail", fn(_, _, route, matched) {
      let assert router.ClearQueue("s") = route
      let assert None = matched.body
      Ok(http_api.no_content())
    })
  let clear = fn(req) {
    http_api.dispatch(routes, Nil, ["sessions", "s", "queue"], req)
  }
  let request = make_request(http.Delete)
  assert clear(request).status == 204
  let malformed =
    request
    |> request.set_header("content-type", "application/json")
    |> request.set_body(<<"{">>)
  assert clear(malformed).status == 400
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

pub fn generated_limits_enforce_the_page_range_while_tail_allows_zero_test() -> Nil {
  let gen =
    qcheck.tuple3(
      qcheck.bounded_int(1, 200),
      qcheck.bounded_int(-20, 0),
      qcheck.bounded_int(201, 250),
    )
  use #(limit, low, high) <- albedo_property.run(40, gen)
  let req = make_request(http.Get)
  let assert Ok(default) =
    http_api.decode_query_request(req, params.decode_list_hosts_query)
  assert default.limit == 50
  let pairs = [#("target", "host"), #("limit", int.to_string(limit))]
  let assert Ok(#(query, raw)) =
    http_api.decode_query_request_with_pairs(
      request.set_query(req, pairs),
      params.decode_list_hosts_query,
    )
  assert query.limit == limit
  assert raw == pairs
  list.each([int.to_string(low), int.to_string(high), "abc"], fn(value) {
    let assert Error(Failure(400, "invalid_request", _)) =
      http_api.decode_query_request(
        request.set_query(req, [#("limit", value)]),
        params.decode_list_hosts_query,
      )
    Nil
  })
  let assert Ok(session) =
    http_api.decode_query_request(
      request.set_query(req, [#("tail", "0")]),
      params.decode_get_session_query,
    )
  assert session.tail == 0
}

pub fn generated_headers_distinguish_missing_from_malformed_or_repeated_test() -> Nil {
  let req = make_request(http.Patch)
  let assert Error(Failure(428, "precondition_required", _)) =
    http_api.decode_headers(req, params.decode_patch_ui_settings_headers)
  let assert Error(Failure(400, "attachment_token_required", _)) =
    http_api.decode_headers(req, params.decode_attach_acp_session_headers)
  let assert Error(Failure(400, "invalid_request", _)) =
    http_api.decode_headers(
      request.set_header(req, "albedo-attachment-token", "bad"),
      params.decode_attach_acp_session_headers,
    )
  let repeated =
    request.Request(..req, headers: [
      #("if-match", "\"a\""),
      #("If-Match", "\"b\""),
    ])
  let assert Error(Failure(400, "invalid_request", _)) =
    http_api.decode_headers(repeated, params.decode_patch_ui_settings_headers)
  Nil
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

pub fn schema_body_rejects_unknown_bad_and_duplicate_fields_test() -> Nil {
  let safe_gen =
    qcheck.non_empty_string_from(qcheck.alphanumeric_ascii_codepoint())
  let gen = qcheck.tuple2(safe_gen, qcheck.bounded_int(0, 10_000))
  albedo_property.run(40, gen, fn(input) {
    let #(name, count) = input
    let decoder =
      albedo_wire.closed(["name", "count"], {
        use decoded_name <- decode.field("name", decode.string)
        use decoded_count <- decode.field("count", decode.int)
        decode.success(#(decoded_name, decoded_count))
      })
    let read = fn(text) {
      make_request(http.Post)
      |> request.set_header("content-type", "application/json")
      |> request.set_body(bit_array.from_string(text))
      |> http_api.schema_body(decoder)
    }
    let object = fn(fields) { json.object(fields) |> json.to_string |> read }
    let named = #("name", json.string(name))

    assert object([named, #("count", json.int(count))]) == Ok(#(name, count))
    let assert Error(Failure(400, "invalid_request", _)) =
      object([named, #("count", json.int(count)), #("extra", json.bool(True))])
    let assert Error(Failure(400, "invalid_request", _)) =
      object([named, #("count", json.string("bad"))])
    let assert Error(Failure(400, "invalid_request", _)) =
      read("{\"name\":\"" <> name <> "\",\"name\":\"dup\",\"count\":1}")
    Nil
  })
}

/// A bodyless route takes no bytes or an empty object, and nothing else.
pub fn empty_body_takes_only_nothing_or_an_empty_object_test() -> Nil {
  let read = fn(text) {
    make_request(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(text))
    |> http_api.empty_body
  }
  assert http_api.empty_body(make_request(http.Post)) == Ok(Nil)
  assert read("{}") == Ok(Nil)
  use text <- list.each(["{\"extra\":1}", "[]", "null", "{} {}"])
  let assert Error(Failure(400, "invalid_request", _)) = read(text)
  Nil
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
