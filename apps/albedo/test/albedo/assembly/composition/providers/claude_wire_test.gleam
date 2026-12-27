//// The Anthropic native Messages wire shape is not exercised by the E2E fake
//// provider, so these tests guard exact paid-mode encoding without credentials.

import albedo/assembly/composition/sdk_c_support
import albedo_bytes/digest
import albedo_ext_claude/fast
import albedo_ext_claude/wire
import albedo_file
import albedo_http/body as request_body
import albedo_model as types
import albedo_openai
import albedo_sdk/token_count
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const api_key = wire.ApiKey("fixture-key")

const home = "/nonexistent"

const subscription =
  wire.Subscription("access-token", "account-uuid", "device-id", "session-id")

fn request(model: String) -> types.Request {
  types.Request(
    model,
    None,
    [types.User("hello")],
    [],
    Some(64_000),
    types.defaults,
  )
}

fn parsed(body: string_tree.StringTree) -> dynamic.Dynamic {
  let assert Ok(bytes) = request_body.materialize(body)
  let assert Ok(text) = bit_array.to_string(bytes)
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn fast_mode_encodes_speed_and_requires_beta_only_for_preview_models_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(body: ga_body, headers: ga_headers, ..)) =
    wire.encode_for_mode(home, api_key, request("claude-opus-5-5"), [], True)
  let ga = parsed(ga_body)
  let assert Ok("fast") = decode.run(ga, decode.at(["speed"], decode.string))
  let assert Ok(beta_header) = dict_header(ga_headers)
  assert !string.contains(beta_header, "fast-mode-2026-02-01")

  let assert Ok(albedo_openai.Exchange(
    body: preview_body,
    headers: preview_headers,
    ..,
  )) = wire.encode_for_mode(home, api_key, request("claude-opus-5"), [], True)
  let preview = parsed(preview_body)
  let assert Ok("fast") =
    decode.run(preview, decode.at(["speed"], decode.string))
  let assert Ok(preview_beta) = dict_header(preview_headers)
  assert string.contains(preview_beta, "fast-mode-2026-02-01")
}

pub fn ordinary_encoder_does_not_add_fast_payload_or_beta_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(body: body, headers: headers, ..)) =
    wire.encode(home, api_key, request("claude-opus-5-5"))
  let value = parsed(body)
  let assert Error(_) = decode.run(value, decode.at(["speed"], decode.string))
  let assert Ok(beta_header) = dict_header(headers)
  assert !string.contains(beta_header, "fast-mode-2026-02-01")
}

pub fn fast_compatibility_is_exact_and_fails_closed_test() -> Nil {
  assert fast.for_model("claude-opus-5-5") != None
  assert fast.for_model("claude-opus-5") != None
  assert fast.for_model("claude-opus-4-8") != None
  assert fast.for_model("claude-opus-4-6") == None
  assert fast.for_model("claude-opus-5-5-20260101") == None
  assert fast.for_model("claude-opus-5-alias") == None
}

pub fn count_body_is_the_prompt_in_claudes_encoding_without_generation_test() -> Nil {
  let request =
    types.Request(
      ..request("claude-opus-5-5"),
      instructions: Some("be brief"),
      tools: [
        types.Tool(
          "read",
          "reads",
          json.object([#("type", json.string("object"))]),
          False,
        ),
      ],
    )
  let assert Ok(body) = wire.count_body(home, subscription, request)
  let text = json.to_string(body)
  assert string.contains(text, "\"model\":\"claude-opus-5-5\"")
  assert string.contains(text, "hello")
  assert string.contains(text, "be brief")
  // The identity and Claude Code's tool names are part of what is counted.
  assert string.contains(text, "You are Claude Code")
  // The billing block rides as plain JSON: no transport attests a count.
  assert string.contains(text, "cch=00000;")
  assert string.contains(text, "\"name\":\"Read\"")
  assert !string.contains(text, "max_tokens")
  assert !string.contains(text, "\"stream\"")
  assert !string.contains(text, "metadata")
  assert !string.contains(text, "context_management")
  assert !string.contains(text, "\"speed\"")
}

pub fn claude_threads_keep_fixed_fields_and_trim_to_the_new_turn_test() -> Nil {
  let base = request("claude-sonnet-5")
  let opts =
    types.Options(
      ..base.options,
      effort: Some(types.Low),
      cache: True,
      shared_instructions: 2,
      thread: Some(types.StartThread),
    )
  let start =
    types.Request(
      ..base,
      instructions: Some("brief"),
      tools: [types.Tool("read", "reads", json.object([]), False)],
      input: [
        types.User("first"),
        types.Assistant("answer"),
        types.User("next"),
      ],
      options: opts,
    )
  let continued =
    types.Request(
      ..start,
      options: types.Options(
        ..opts,
        thread: Some(types.ContinueThread("msg_previous")),
      ),
    )
  list.each([subscription, api_key], fn(auth) {
    let assert Ok(albedo_openai.Exchange(
      body: full,
      headers: create_headers,
      ..,
    )) = wire.encode(home, auth, start)
    let assert Ok(albedo_openai.Exchange(
      body: delta,
      headers: continue_headers,
      ..,
    )) = wire.encode(home, auth, continued)
    let full = parsed(full)
    let delta = parsed(delta)
    // Two system blocks, the last tool, and the last input. The continuation
    // sends only the last input's mark; the thread retains system and tools.
    assert cache_mark_count(full) == 4
    assert cache_mark_count(delta) == 1
    let role = decode.at(["role"], decode.string)
    let roles = decode.at(["messages"], decode.list(role))
    let assert Ok(["user", "assistant", "user"]) = decode.run(full, roles)
    let assert Ok(["user"]) = decode.run(delta, roles)
    let assert Ok([next]) =
      decode.run(delta, decode.at(["messages"], decode.list(decode.dynamic)))
    let assert Ok(["next"]) =
      decode.run(
        next,
        decode.at(["content"], decode.list(decode.at(["text"], decode.string))),
      )
    let assert Ok("create") =
      decode.run(full, decode.at(["thread", "type"], decode.string))
    let assert Ok("continue") =
      decode.run(delta, decode.at(["thread", "type"], decode.string))
    let assert Ok("msg_previous") =
      decode.run(
        delta,
        decode.at(["thread", "previous_message_id"], decode.string),
      )
    list.each(["system", "tools"], fn(field) {
      let assert Ok(_) = decode.run(full, decode.at([field], decode.dynamic))
      let assert Error(_) =
        decode.run(delta, decode.at([field], decode.dynamic))
    })
    list.each(
      ["model", "thinking", "output_config", "context_management"],
      fn(field) {
        let assert Ok(value) =
          decode.run(full, decode.at([field], decode.dynamic))
        assert decode.run(delta, decode.at([field], decode.dynamic))
          == Ok(value)
      },
    )
    let assert Ok(betas) = dict_header(create_headers)
    assert dict_header(continue_headers) == Ok(betas)
    assert list.contains(string.split(betas, ","), "message-threads-2026-08-12")
    let token_count.Endpoint(headers: count_headers, ..) =
      wire.count_endpoint(auth, start)
    let assert Ok(count_betas) = dict_header(count_headers)
    assert !string.contains(count_betas, "message-threads")
  })
}

fn cache_mark_count(body: dynamic.Dynamic) -> Int {
  json.to_string(types.encode_value(body))
  |> string.split("\"cache_control\"")
  |> list.length
  |> fn(parts) { parts - 1 }
}

pub fn threaded_claude_without_thinking_does_not_request_a_thinking_edit_test() -> Nil {
  let base = request("claude-haiku-4-5")
  let start =
    types.Request(
      ..base,
      options: types.Options(..base.options, thread: Some(types.StartThread)),
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(home, subscription, start)
  let value = parsed(body)
  let assert Error(_) =
    decode.run(value, decode.at(["context_management"], decode.dynamic))
  let assert Ok("create") =
    decode.run(value, decode.at(["thread", "type"], decode.string))
  Nil
}

fn with_home(run: fn(String) -> Nil) -> Nil {
  sdk_c_support.home(run)
}

/// Anthropic's count endpoint refuses uploaded files, so a request with an
/// image the account has uploaded is not counted at all; the same image not
/// yet uploaded goes inline and is.
pub fn a_request_with_an_uploaded_image_is_not_counted_test() -> Nil {
  with_home(fn(home) {
    let payload = "iVBORw0KGgo="
    let assert Ok(image) = types.image("image/png", payload, 2, 2, 8)
    let looked =
      types.Request(..request("claude-opus-5-5"), input: [
        types.UserImage("look", [image]),
      ])
    let assert Ok(_) = wire.count_body(home, subscription, looked)
    let uploaded =
      json.object([
        #(
          wire.owner(subscription),
          json.object([
            #(
              digest.sha256(<<payload:utf8>>) |> digest.hex,
              json.object([#("id", json.string("file_1"))]),
            ),
          ]),
        ),
      ])
    let assert Ok(Nil) =
      albedo_file.write_private(albedo_file.join(home, "claude-files.json"), <<
        json.to_string(uploaded):utf8,
      >>)
    let assert Error(types.Unsupported(_)) =
      wire.count_body(home, subscription, looked)
    Nil
  })
}

pub fn count_endpoint_carries_the_credential_and_identity_test() -> Nil {
  let model = request("claude-opus-5-5")
  let token_count.Endpoint(url, headers, field, _, absence) =
    wire.count_endpoint(subscription, model)
  assert url == "https://api.anthropic.com/v1/messages/count_tokens"
  assert field == ["input_tokens"]
  assert absence == token_count.AnyRefusal
  let sent = dict.from_list(headers)
  assert dict.get(sent, "authorization") == Ok("Bearer access-token")
  assert dict.get(sent, "x-app") == Ok("cli")
  let assert Ok(betas) = dict.get(sent, "anthropic-beta")
  assert string.contains(betas, "oauth-2025-04-20")
  assert !string.contains(betas, "fast-mode")
  assert !string.contains(betas, "effort")

  let token_count.Endpoint(headers: key_headers, absence: key_absence, ..) =
    wire.count_endpoint(api_key, model)
  assert key_absence == token_count.NotFound
  let key_sent = dict.from_list(key_headers)
  assert dict.get(key_sent, "x-api-key") == Ok("fixture-key")
  assert dict.get(key_sent, "x-app") == Error(Nil)
}

fn dict_header(headers: List(#(String, String))) -> Result(String, Nil) {
  headers
  |> dict.from_list
  |> dict.get("anthropic-beta")
}

// A transcript from before the shared codec move, including its historical tag
// and Claude Code alias. Keep this fixture independent of today's reducer.
const saved_claude_turn =
  "{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"plan\",\"tool_calls\":[{\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}],\"reasoning_details\":[{\"type\":\"claude.blocks\",\"model\":\"claude-opus-5-5\",\"blocks\":[{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"saved-signature\"},{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":\"Read\",\"input\":{}}]}]}"

pub fn historical_claude_alias_detail_replays_native_blocks_unchanged_test() -> Nil {
  let assert Ok(item) =
    json.parse(saved_claude_turn, types.replay_decoder(types.ChatCompletions))
  let base = request("claude-opus-5-5")
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(
      home,
      api_key,
      types.Request(..base, input: [types.Replay(item)]),
    )
  let assert Ok([blocks]) =
    decode.run(
      parsed(body),
      decode.at(
        ["messages"],
        decode.list(decode.at(["content"], decode.dynamic)),
      ),
    )
  assert json.to_string(types.encode_value(blocks))
    == "[{\"signature\":\"saved-signature\",\"thinking\":\"plan\",\"type\":\"thinking\"},{\"id\":\"call-1\",\"input\":{},\"name\":\"Read\",\"type\":\"tool_use\"}]"
}

pub fn native_call_identity_must_match_even_when_its_name_is_a_valid_alias_test() -> Nil {
  // Only the native ID differs. Reusing it would leave an unmatched tool result.
  let saved =
    string.replace(
      saved_claude_turn,
      "\"type\":\"tool_use\",\"id\":\"call-1\"",
      "\"type\":\"tool_use\",\"id\":\"different-call\"",
    )
  let assert Ok(item) =
    json.parse(saved, types.replay_decoder(types.ChatCompletions))
  let base = request("claude-opus-5-5")
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(
      home,
      api_key,
      types.Request(..base, input: [
        types.Replay(item),
        types.ToolOutput("call-1", "result", []),
      ]),
    )
  let encoded = string_tree.to_string(body)
  assert string.contains(
    encoded,
    "\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":\"Read\"",
  )
  assert string.contains(encoded, "\"tool_use_id\":\"call-1\"")
  assert !string.contains(encoded, "different-call")
  assert !string.contains(encoded, "saved-signature")
}

pub fn malformed_native_call_identity_uses_portable_replay_test() -> Nil {
  let native =
    "{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":\"Read\",\"input\":{}}"
  list.each(
    [
      "null",
      "[]",
      "{}",
      "{\"type\":null}",
      "{\"type\":42}",
      "{\"type\":\"\"}",
      "{\"type\":\"tool_use\",\"name\":\"Read\"}",
      "{\"type\":\"tool_use\",\"id\":null,\"name\":\"Read\"}",
      "{\"type\":\"tool_use\",\"id\":42,\"name\":\"Read\"}",
      "{\"type\":\"tool_use\",\"id\":\"call-1\"}",
      "{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":null}",
      "{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":[]}",
      "{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":\"read\"}",
    ],
    fn(block) {
      let encoded =
        replay_saved(string.replace(saved_claude_turn, native, block))
      assert string.contains(encoded, native)
      assert string.contains(encoded, "\"type\":\"text\",\"text\":\"plan\"")
      assert !string.contains(encoded, "saved-signature")
    },
  )
  // Even matching empty identities are malformed, not compatible native calls.
  list.each(["call-1", "read"], fn(identity) {
    let saved = string.replace(saved_claude_turn, identity, "")
    let saved = case identity {
      "read" -> string.replace(saved, "Read", "")
      _ -> saved
    }
    assert !string.contains(replay_saved(saved), "saved-signature")
  })
}

pub fn native_calls_require_full_cardinality_and_order_test() -> Nil {
  let first =
    "{\"type\":\"tool_use\",\"id\":\"call-1\",\"name\":\"Read\",\"input\":{}}"
  let second =
    "{\"type\":\"tool_use\",\"id\":\"call-2\",\"name\":\"invented\",\"input\":{}}"
  let portable =
    "{\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}"
  let saved =
    string.replace(
      saved_claude_turn,
      portable,
      portable
        <> ",{\"id\":\"call-2\",\"type\":\"function\",\"function\":{\"name\":\"invented\",\"arguments\":\"{}\"}}",
    )
  // A model-invented name need not appear in the current tool registry.
  let valid = replay_saved(string.replace(saved, first, first <> "," <> second))
  assert string.contains(valid, "saved-signature")
  assert string.contains(
    valid,
    "{\"id\":\"call-1\",\"input\":{},\"name\":\"Read\",\"type\":\"tool_use\"},{\"id\":\"call-2\",\"input\":{},\"name\":\"invented\",\"type\":\"tool_use\"}",
  )
  list.each([first, second <> "," <> first, first <> "," <> first], fn(blocks) {
    let encoded = replay_saved(string.replace(saved, first, blocks))
    assert !string.contains(encoded, "saved-signature")
    assert string.contains(encoded, first <> "," <> second)
  })
  let extra =
    replay_saved(string.replace(
      saved_claude_turn,
      first,
      first <> "," <> second,
    ))
  assert !string.contains(extra, "saved-signature")
  assert !string.contains(extra, "call-2")
}

fn replay_saved(saved: String) -> String {
  let assert Ok(item) =
    json.parse(saved, types.replay_decoder(types.ChatCompletions))
  let base = request("claude-opus-5-5")
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(
      home,
      api_key,
      types.Request(..base, input: [types.Replay(item)]),
    )
  string_tree.to_string(body)
}
