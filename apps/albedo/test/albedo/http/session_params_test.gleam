//// Unit tests for daemon JSON route preflight (`server.preflight_json_route`)
//// and typed parameter/header validation across migrated session HTTP handlers.

import albedo/http/http_api
import albedo/http/sessions/http_active_output
import albedo/http/sessions/http_session_actions
import albedo/http/sessions/http_sessions
import albedo/http/sessions/http_transcript
import albedo/lifecycle/server
import albedo/platform/refusal
import albedo/records/commands/shell_commands
import albedo/session/registry
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/oauth_flows
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/result
import mist

fn base_request(
  method: http.Method,
  path: String,
) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(method)
  |> request.set_path(path)
  |> request.set_body(<<>>)
}

fn with_query(
  req: request.Request(BitArray),
  query: String,
) -> request.Request(BitArray) {
  request.Request(..req, query: Some(query))
}

fn response_body(res: response.Response(mist.ResponseData)) -> String {
  let assert mist.Bytes(tree) = res.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  text
}

fn problem_code(res: response.Response(mist.ResponseData)) -> String {
  let assert Ok(code) =
    json.parse(response_body(res), decode.at(["code"], decode.string))
  code
}

fn dummy_config() -> registry.Config {
  let assert Ok(oauth) = oauth_flows.start()
  registry.Config(
    home: "/tmp",
    token: "secret",
    idle_ms: 1000,
    unload_ms: 1000,
    budget_kb: Some(1024),
    state_expiry_seconds: 60,
    image_retention_seconds: 60,
    tick_ms: 1000,
    oauth:,
    halt: fn() { Nil },
  )
}

/// The HTTP range must cover all retained bytes and reject larger requests
/// before looking up a command, even if the storage limits change.
pub fn shell_output_query_matches_retention_and_page_limits_test() -> Nil {
  let decode_range = fn(offset, limit) {
    params.decode_get_shell_command_output_query([
      #("offset", int.to_string(offset)),
      #("limit", int.to_string(limit)),
    ])
  }
  let end = shell_commands.output_limit
  let page = shell_commands.page_limit
  let assert Ok(_) = decode_range(end, page)
  let assert Error(_) = decode_range(end + 1, page)
  let assert Error(_) = decode_range(0, page + 1)
  Nil
}

pub fn continuation_preserves_the_explicit_query_even_at_the_default_limit_test() -> Nil {
  let req = base_request(http.Get, "/hosts")
  let token =
    http_api.continuation_token("secret", req, [#("limit", "50")], "rev", 50)
  let next = fn(pairs) {
    use #(_, raw) <- result.try(sdk_http_api.decode_query_request_with_pairs(
      request.set_query(req, [#("next", token), ..pairs]),
      params.decode_list_hosts_query,
    ))
    http_api.page_offset("secret", req, raw, "rev", 0)
  }
  assert next([#("limit", "50")]) == Ok(50)
  let assert Error(sdk_http_api.Failure(400, "invalid_request", _)) = next([])
  Nil
}

pub fn preflight_enforces_accept_empty_body_and_empty_query_test() -> Nil {
  // Accept negotiation applies to JSON daemon routes.
  let unaccepted =
    base_request(http.Get, "/sessions")
    |> request.set_header("accept", "text/plain")
  let assert Error(sdk_http_api.Failure(status: 406, code: "not_acceptable", ..)) =
    server.preflight_json_route(router.ListSessions, unaccepted)

  // Queryless routes reject unknown query parameters, while query-bearing routes
  // defer parameter parsing to their typed decoders.
  let unexpected_query =
    base_request(http.Get, "/sessions/s1/status")
    |> with_query("unexpected=1")
  let assert Error(sdk_http_api.Failure(
    status: 400,
    code: "invalid_request",
    ..,
  )) =
    server.preflight_json_route(router.GetSessionStatus("s1"), unexpected_query)

  let valid_session_query =
    base_request(http.Get, "/sessions/s1")
    |> with_query("tail=10")
  assert server.preflight_json_route(
      router.GetSession("s1"),
      valid_session_query,
    )
    == Ok(Nil)

  // GET ignores drained body bytes even without Content-Type (HTTP framing).
  let body_on_get =
    base_request(http.Get, "/server")
    |> request.set_body(<<"{}":utf8>>)
  assert server.preflight_json_route(router.GetServer, body_on_get) == Ok(Nil)

  // Bodyless mutation routes reject non-empty bodies while allowing empty or `{}`.
  let body_on_delete =
    base_request(http.Delete, "/sessions/s1/inputs/i1/hold")
    |> request.set_header("content-type", "application/json")
    |> request.set_body(<<"{\"extra\":1}":utf8>>)
  let assert Error(sdk_http_api.Failure(
    status: 400,
    code: "invalid_request",
    ..,
  )) =
    server.preflight_json_route(router.ReleaseInput("s1", "i1"), body_on_delete)

  let empty_json_on_delete =
    base_request(http.Delete, "/sessions/s1/inputs/i1/hold")
    |> request.set_header("content-type", "application/json")
    |> request.set_body(<<"{}":utf8>>)
  assert server.preflight_json_route(
      router.ReleaseInput("s1", "i1"),
      empty_json_on_delete,
    )
    == Ok(Nil)

  // Routes that declare a request body pass through to handler body decoding.
  let create_with_body =
    base_request(http.Put, "/sessions/s1")
    |> request.set_header("content-type", "application/json")
    |> request.set_body(<<"{\"kind\":\"new\"}":utf8>>)
  assert server.preflight_json_route(
      router.CreateSession("s1"),
      create_with_body,
    )
    == Ok(Nil)
}

pub fn session_create_and_patch_preserve_precondition_and_header_status_codes_test() -> Nil {
  let config = dummy_config()
  let dead_registry = process.new_subject()

  // Missing If-None-Match on PUT /sessions/{id} returns 428 precondition_required.
  let missing_create = base_request(http.Put, "/sessions/s1")
  let missing_create_res =
    http_sessions.create(config, dead_registry, "s1", missing_create)
  assert missing_create_res.status == 428
  assert problem_code(missing_create_res) == "precondition_required"

  // Non-wildcard If-None-Match on PUT /sessions/{id} returns 400 invalid_request.
  let wrong_create =
    base_request(http.Put, "/sessions/s1")
    |> request.set_header("if-none-match", "\"etag\"")
  let wrong_create_res =
    http_sessions.create(config, dead_registry, "s1", wrong_create)
  assert wrong_create_res.status == 400
  assert problem_code(wrong_create_res) == "invalid_request"

  // Malformed Albedo-Attachment-Token on PUT /sessions/{id} returns 400 invalid_request.
  let bad_token_create =
    base_request(http.Put, "/sessions/s1")
    |> request.set_header("if-none-match", "*")
    |> request.set_header("albedo-attachment-token", "not-a-valid-token")
  let bad_token_res =
    http_sessions.create(config, dead_registry, "s1", bad_token_create)
  assert bad_token_res.status == 400
  assert problem_code(bad_token_res) == "invalid_request"

  // Missing If-Match on PATCH /sessions/{id} returns 428 precondition_required.
  let patch_missing_if_match =
    base_request(http.Patch, "/sessions/s1")
    |> request.set_header("content-type", "application/merge-patch+json")
    |> request.set_body(<<"{\"name\":\"renamed\"}":utf8>>)
  let patch_res =
    http_session_actions.patch(dead_registry, "s1", patch_missing_if_match)
  assert patch_res.status == 428
  assert problem_code(patch_res) == "precondition_required"

  // Invalid scope on DELETE /sessions/{id} returns 400 invalid_request.
  let bad_delete =
    base_request(http.Delete, "/sessions/s1")
    |> with_query("scope=invalid")
  let bad_delete_res =
    http_session_actions.delete(config, dead_registry, "s1", bad_delete)
  assert bad_delete_res.status == 400
  assert problem_code(bad_delete_res) == "invalid_request"
}

pub fn transcript_history_and_contents_reject_invalid_queries_test() -> Nil {
  let storage = Error(refusal.SessionNotFound)

  list.each(
    [
      "unknown=1",
      "view=bogus",
      "limit=0",
      "limit=201",
      "before=-1",
      "before=1&after=2",
      "before=1&next=abc",
      "limit=10&limit=20",
    ],
    fn(query) {
      let req =
        base_request(http.Get, "/sessions/s1/history")
        |> with_query(query)
      let res = http_transcript.history("secret", storage, "s1", req)
      assert res.status == 400 as query
      assert problem_code(res) == "invalid_request" as query
    },
  )

  // Valid history query proceeds past parameter validation to storage lookup (404).
  let valid_req =
    base_request(http.Get, "/sessions/s1/history")
    |> with_query("view=checkpoints&limit=50&before=10")
  let valid_res = http_transcript.history("secret", storage, "s1", valid_req)
  assert valid_res.status == 404

  // History content batch requires `entries` and rejects unknown parameters.
  let missing_entries = base_request(http.Get, "/sessions/s1/history/contents")
  let missing_res =
    http_transcript.contents("secret", storage, "s1", missing_entries)
  assert missing_res.status == 400
  assert problem_code(missing_res) == "invalid_request"

  let valid_contents =
    base_request(http.Get, "/sessions/s1/history/contents")
    |> with_query("entries=1-text")
  let valid_contents_res =
    http_transcript.contents("secret", storage, "s1", valid_contents)
  assert valid_contents_res.status == 404
}

pub fn transcript_image_validates_query_and_duplicate_headers_test() -> Nil {
  let storage = Error(refusal.SessionNotFound)

  let bad_edge =
    base_request(http.Get, "/sessions/s1/history/1/image")
    |> with_query("edge=300")
  let bad_edge_res =
    http_transcript.image(storage, "s1", "1", "image", bad_edge)
  assert bad_edge_res.status == 400
  assert problem_code(bad_edge_res) == "invalid_request"

  let dup_header =
    base_request(http.Get, "/sessions/s1/history/1/image")
    |> with_query("edge=256")
    |> request.prepend_header("if-none-match", "\"a\"")
    |> request.prepend_header("if-none-match", "\"b\"")
  let dup_res = http_transcript.image(storage, "s1", "1", "image", dup_header)
  assert dup_res.status == 400
  assert problem_code(dup_res) == "invalid_request"

  let valid =
    base_request(http.Get, "/sessions/s1/history/1/image")
    |> with_query("edge=512&v=abc")
    |> request.set_header("if-none-match", "\"abc\"")
    |> request.set_header("range", "bytes=0-10")
  let valid_res = http_transcript.image(storage, "s1", "1", "image", valid)
  assert valid_res.status == 404
}

pub fn active_output_content_requires_snapshot_and_rejects_unknown_params_test() -> Nil {
  let config = dummy_config()
  let storage = Error(refusal.SessionNotFound)

  let missing = base_request(http.Get, "/sessions/s1/active-output/c1")
  let missing_res =
    http_active_output.content(config, storage, "s1", "c1", missing)
  assert missing_res.status == 400
  assert problem_code(missing_res) == "invalid_request"

  let unknown =
    base_request(http.Get, "/sessions/s1/active-output/c1")
    |> with_query("snapshot=abc&extra=1")
  let unknown_res =
    http_active_output.content(config, storage, "s1", "c1", unknown)
  assert unknown_res.status == 400
  assert problem_code(unknown_res) == "invalid_request"
}
