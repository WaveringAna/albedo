// Signed Claude SSE replay, schema unions, billing hashes, and stored-credential enumeration have edge cases absent from the fake E2E provider.
import albedo/agent/model_loop/loop
import albedo/support/scratch
import albedo/support/turn_harness as h
import albedo_anthropic/schema as schemas
import albedo_anthropic/stream as messages_stream
import albedo_ext_claude/accounts as claude_accounts
import albedo_ext_claude/billing
import albedo_ext_claude/wire
import albedo_http/body as request_body
import albedo_model as types
import albedo_model/cost
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_openai/request
import albedo_sdk/extension
import albedo_sdk/message_content as events
import albedo_sdk/projection
import albedo_sdk/python_repair
import albedo_sdk/transcript
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

// 2x3 PNG header, enough for dimension decoding.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAAD"

const no_files_home = "/nonexistent"

const subscription =
  wire.Subscription(
    "token",
    "11111111-2222-4333-8444-555555555555",
    "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
  )

pub fn claude_tool_schema_accepts_branch_only_root_union_test() -> Nil {
  let assert Ok(schema) =
    json.parse(
      "{
  \"oneOf\": [
    {
      \"type\": \"object\",
      \"properties\": {
        \"urls\": {
          \"type\": \"array\"
        }
      },
      \"required\": [
        \"urls\"
      ]
    },
    {
      \"type\": \"object\",
      \"properties\": {
        \"ids\": {
          \"type\": \"array\"
        }
      },
      \"required\": [
        \"ids\"
      ]
    }
  ]
}",
      decode.dynamic,
    )
  let normalized = schemas.normalize(types.encode_value(schema))
  let assert Ok(value) = json.parse(json.to_string(normalized), decode.dynamic)
  let assert Ok(props) =
    decode.run(
      value,
      decode.at(["properties"], decode.dict(decode.string, decode.dynamic)),
    )
  assert list.length(dict.to_list(props)) == 2
  let assert Ok("object") =
    decode.run(value, decode.at(["type"], decode.string))
  let assert Ok(hint) =
    decode.run(value, decode.at(["description"], decode.string))
  assert string.contains(hint, "urls or ids")
}

pub fn claude_schema_preserves_metadata_and_merge_precedence_in_requests_test() -> Nil {
  let assert Ok(schema) =
    json.parse(
      "{
  \"$schema\": \"https://json-schema.org/draft/2020-12/schema\",
  \"$defs\": {
    \"choice\": {
      \"anyOf\": [
        {
          \"type\": \"string\"
        },
        {
          \"type\": \"null\"
        }
      ]
    }
  },
  \"x-metadata\": {
    \"values\": [
      null,
      true,
      2.5,
      {
        \"nested\": [
          \"keep\"
        ]
      }
    ]
  },
  \"additionalProperties\": false,
  \"description\": \"Choose inputs\",
  \"properties\": {
    \"shared\": {
      \"$ref\": \"#/$defs/choice\",
      \"x-custom\": [
        false,
        null
      ]
    }
  },
  \"required\": [
    \"root\",
    \"root\"
  ],
  \"allOf\": [
    {
      \"properties\": {
        \"shared\": {
          \"type\": \"integer\"
        },
        \"mode\": {
          \"oneOf\": [
            {
              \"const\": \"a\"
            },
            {
              \"const\": \"b\"
            }
          ]
        }
      },
      \"required\": [
        \"mode\"
      ]
    }
  ],
  \"oneOf\": [
    {
      \"properties\": {
        \"left\": {
          \"type\": \"string\"
        },
        \"collision\": {
          \"const\": \"first\"
        }
      },
      \"required\": [
        \"common\",
        \"left\"
      ]
    },
    {
      \"properties\": {
        \"right\": {
          \"type\": \"string\"
        },
        \"collision\": {
          \"const\": \"second\"
        }
      },
      \"required\": [
        \"right\",
        \"common\"
      ]
    }
  ],
  \"anyOf\": [
    {
      \"properties\": {
        \"extra\": {
          \"type\": \"boolean\"
        }
      },
      \"required\": [
        \"common\",
        \"extra\"
      ]
    },
    {
      \"properties\": {
        \"other\": false
      },
      \"required\": [
        \"other\",
        \"common\"
      ]
    }
  ]
}",
      decode.dynamic,
    )
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.User("hi")],
      [types.Tool("inputs", "Choose inputs", types.encode_value(schema), False)],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let assert Ok(value) = json.parse(sent(body), decode.dynamic)
  let assert Ok([tool]) =
    decode.run(value, decode.at(["tools"], decode.list(decode.dynamic)))
  let assert Ok(actual) =
    decode.run(tool, decode.at(["input_schema"], decode.dynamic))
  let assert Ok(expected) =
    json.parse(
      "{
  \"$schema\": \"https://json-schema.org/draft/2020-12/schema\",
  \"$defs\": {
    \"choice\": {
      \"anyOf\": [
        {
          \"type\": \"string\"
        },
        {
          \"type\": \"null\"
        }
      ]
    }
  },
  \"x-metadata\": {
    \"values\": [
      null,
      true,
      2.5,
      {
        \"nested\": [
          \"keep\"
        ]
      }
    ]
  },
  \"additionalProperties\": false,
  \"description\": \"Choose inputs; Exactly one of: common + left or right + common; At least one of: common + extra or other + common\",
  \"properties\": {
    \"shared\": {
      \"$ref\": \"#/$defs/choice\",
      \"x-custom\": [
        false,
        null
      ]
    },
    \"mode\": {
      \"oneOf\": [
        {
          \"const\": \"a\"
        },
        {
          \"const\": \"b\"
        }
      ]
    },
    \"left\": {
      \"type\": \"string\"
    },
    \"collision\": {
      \"const\": \"first\"
    },
    \"right\": {
      \"type\": \"string\"
    },
    \"extra\": {
      \"type\": \"boolean\"
    },
    \"other\": false
  },
  \"required\": [
    \"common\",
    \"mode\",
    \"root\"
  ],
  \"type\": \"object\"
}",
      decode.dynamic,
    )
  assert actual == expected
  assert decode.run(tool, decode.at(["eager_input_streaming"], decode.bool))
    == Ok(True)
}

pub fn claude_stream_preserves_tool_calls_and_replay_test() -> Nil {
  let chunks = [
    "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":12,\"output_tokens\":0,\"cache_read_input_tokens\":200,\"cache_creation_input_tokens\":14}}}",
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hello\"}}",
    "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tool_1\",\"name\":\"Bash\",\"input\":{}}}",
    "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"pwd\\\"}\"}}",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":7}}",
    "{\"type\":\"message_stop\"}",
  ]
  let reducer =
    wire.reducer("claude-opus-5-5", [
      types.Tool("bash", "run", json.object([]), False),
    ])
  let assert Ok(turn) = feed_all(reducer, chunks)
  let assert [call] = turn.tool_calls
  assert call.name == "bash"
  assert call.arguments == "{\"command\":\"pwd\"}"
  assert turn.call_indices == [#("tool_1", 1)]
  assert turn.finish == types.ToolCalls
  let assert Some(usage) = turn.usage
  assert usage.input_tokens == 226
  assert usage.output_tokens == 7
  assert usage.cached_input_tokens == Some(200)
  assert usage.cache_creation_tokens == Some(14)
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [
        types.User("start"),
        types.Replay(list_first(turn.output)),
        types.ToolOutput("tool_1", "ok", []),
      ],
      [],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let assert Ok(value) = json.parse(sent(body), decode.dynamic)
  let assert Ok(names) =
    decode.run(
      value,
      decode.at(["messages"], decode.list(decode.at(["role"], decode.string))),
    )
  assert names == ["user", "assistant", "user"]
  let encoded = sent(body)
  assert string.contains(encoded, "tool_result")
  assert string.contains(encoded, "tool_use")
  assert string.contains(encoded, "hello")
}

pub fn foreign_raw_names_with_same_model_rebuild_claude_calls_and_results_test() -> Nil {
  let model = "claude-opus-5-5"
  let tools = [types.Tool("read", "read", json.object([]), False)]
  let chunks = [
    "{\"type\":\"message_start\",\"message\":{\"id\":\"foreign\"}}",
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"foreign-signature\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"foreign-signature\"}}",
    "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"read-1\",\"name\":\"read\",\"input\":{}}}",
    // A model-invented MCP tool must use the same mapping as a registered tool.
    "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"unknown-1\",\"name\":\"mcp_invented\",\"input\":{}}}",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}",
    "{\"type\":\"message_stop\"}",
  ]
  let assert Ok(turn) =
    feed_all(messages_stream.reducer(model, tools, cost.none), chunks)
  let request =
    types.Request(
      model,
      None,
      [
        types.Replay(list_first(turn.output)),
        types.ToolOutput("read-1", "read result", []),
        types.ToolOutput("unknown-1", "unknown result", []),
      ],
      tools,
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let encoded = sent(body)
  assert string.contains(encoded, "\"name\":\"Read\"")
  assert string.contains(
    encoded,
    "\"name\":\"" <> wire.claude_name("mcp_invented") <> "\"",
  )
  assert string.contains(encoded, "\"tool_use_id\":\"read-1\"")
  assert string.contains(encoded, "\"tool_use_id\":\"unknown-1\"")
  assert string.contains(encoded, "\"type\":\"text\",\"text\":\"plan\"")
  assert !string.contains(encoded, "foreign-signature")
}

pub fn claude_refusal_details_and_text_reach_failure_message_test() -> Nil {
  let assert Ok(turn) =
    feed_all(wire.reducer("claude-opus-5-5", []), [
      "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_refusal\"}}",
      "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
      "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"I can’t help with that request.\"}}",
      "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"policy\",\"explanation\":\"private credentials\"}}}",
      "{\"type\":\"message_stop\"}",
    ])
  let failure =
    loop.stopped_message(
      turn.finish,
      turn.output,
      extension.NoCeiling,
      types.Request("claude-opus-5-5", None, [], [], None, types.defaults),
      "https://api.anthropic.com",
    )
  assert string.starts_with(
    failure,
    "the provider's filter blocked this reply (policy): private credentials",
  )
  assert string.contains(failure, "I can’t help with that request.")
}

fn signed_answer(model: String) -> #(List(String), types.Turn) {
  let chunks = [
    "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":3,\"output_tokens\":0}}}",
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"weighing \"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"options\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_1\"}}",
    "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}",
    "{\"type\":\"message_stop\"}",
  ]
  feed_thinking(wire.reducer(model, []), chunks, [])
}

/// Removing a retry note before replaying the signed thinking it elicited
/// changes the prefix Claude checks against the signature.
pub fn the_nudge_stays_before_the_thinking_it_elicited_test() -> Nil {
  let model = "claude-opus-5-6"
  let #(_, answer) = signed_answer(model)
  let reply = h.Reply([], h.Ends(answer))
  let harness =
    h.start_chat(
      [h.Reply([], h.Ends(h.text_turn(""))), reply, reply],
      h.Catalog([#(model, [types.High])], Some("high")),
    )
  list.each(["start", "next"], fn(text) {
    let _ = h.say(harness, text)
    h.idle(harness, 20_000)
  })
  let assert [_, retry, next] = h.requests(harness)
  h.stop(harness)
  let assert [prompt] = message_blocks(retry)
  let assert [replayed, [thinking, _], _] = message_blocks(next)
  assert decode.run(thinking, decode.at(["signature"], decode.string))
    == Ok("sig_1")
  let text = decode.run(_, decode.at(["text"], decode.string))
  let assert Ok([question, nudge]) = list.try_map(prompt, text)
  assert string.contains(nudge, "your previous response ended with no reply")
  assert list.try_map(replayed, text) == Ok([question, nudge])
}

fn message_blocks(request: types.Request) -> List(List(Dynamic)) {
  let assert Ok(exchange) =
    wire.encode(no_files_home, subscription, limited(request))
  let content = decode.at(["content"], decode.list(decode.dynamic))
  let assert Ok(blocks) =
    json.parse(
      sent(exchange.body),
      decode.at(["messages"], decode.list(content)),
    )
  blocks
}

pub fn claude_stream_shows_thinking_and_replays_it_signed_test() -> Nil {
  let #(deltas, turn) = signed_answer("claude-opus-5-5")
  assert deltas == ["weighing ", "options"]
  let item = list_first(turn.output)
  assert events.thinking_text(item) == "weighing options"
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.User("start"), types.Replay(item), types.User("next")],
      [],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let assert Ok(value) = json.parse(sent(body), decode.dynamic)
  let block = fn(name) {
    decode.at(
      ["messages"],
      decode.list(decode.at(
        ["content"],
        decode.list(decode.optional_field(
          name,
          "",
          decode.string,
          decode.success,
        )),
      )),
    )
  }
  let assert Ok([_, [thinking, _], _]) = decode.run(value, block("thinking"))
  assert thinking == "weighing options"
  let assert Ok([_, [signature, _], _]) = decode.run(value, block("signature"))
  assert signature == "sig_1"
  let assert Ok([_, native, _]) =
    decode.run(
      value,
      decode.at(
        ["messages"],
        decode.list(decode.at(["content"], decode.dynamic)),
      ),
    )
  assert json.to_string(types.encode_value(native))
    == "[{\"signature\":\"sig_1\",\"thinking\":\"weighing options\",\"type\":\"thinking\"},{\"text\":\"done\",\"type\":\"text\"}]"

  let entry =
    transcript.Entry(
      types.Replay(item),
      None,
      Some("claude"),
      None,
      None,
      None,
      False,
    )
  let assert Ok([types.Assistant("done"), types.Assistant(summary)]) =
    projection.for_model(
      [entry],
      "codex",
      types.Responses,
      python_repair.replay_item,
    )
  assert summary == "weighing options"
  let assert Ok(codex_body) =
    request.encode(
      types.Responses,
      types.Request(
        "gpt-5",
        None,
        [types.Assistant(summary)],
        [],
        None,
        types.defaults,
      ),
    )
  assert string.contains(sent(codex_body), "weighing options")

  let changed =
    types.Request(
      "claude-sonnet-4-6",
      None,
      [types.Replay(item)],
      [],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: switched, ..)) =
    wire.encode(no_files_home, subscription, limited(changed))
  assert string.contains(sent(switched), "weighing options")
  assert !string.contains(sent(switched), "sig_1")
}

pub fn codex_reasoning_summary_survives_transfer_to_claude_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"first\"},{\"type\":\"summary_text\",\"text\":\"second\"}],\"encrypted_content\":\"sealed-reasoning\"}",
      types.replay_decoder(types.Responses),
    )
  let entry =
    transcript.Entry(
      types.Replay(item),
      None,
      Some("codex"),
      None,
      None,
      None,
      False,
    )
  let assert Ok([types.Assistant(summary)]) =
    projection.for_model(
      [entry],
      "other-codex",
      types.Responses,
      python_repair.replay_item,
    )
  assert summary == "first\n\nsecond"
  let assert Ok([types.Replay(projected)]) =
    projection.for_model(
      [entry],
      "claude",
      types.ChatCompletions,
      python_repair.replay_item,
    )
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.Replay(projected)],
      [],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let sent = sent(body)
  assert !string.contains(sent, "[Reasoning summary]")
  assert string.contains(sent, "first")
  assert string.contains(sent, "second")
  assert !string.contains(sent, "sealed-reasoning")
}

/// Feeds every chunk and keeps the thinking deltas the stream emitted.
fn feed_thinking(
  reducer: Reducer,
  chunks: List(String),
  deltas: List(String),
) -> #(List(String), types.Turn) {
  let assert [chunk, ..rest] = chunks
  let assert Ok(#(next, emitted, turn)) = reducer.feed(chunk)
  let deltas =
    list.fold(emitted, deltas, fn(deltas, event) {
      case event {
        types.ThinkingDelta(text) -> [text, ..deltas]
        _ -> deltas
      }
    })
  case turn {
    Some(turn) -> #(list.reverse(deltas), turn)
    None -> feed_thinking(next, rest, deltas)
  }
}

pub fn claude_billing_hash_agrees_across_chunk_boundaries_test() -> Nil {
  let body =
    string.repeat(
      "{\"messages\":[{\"role\":\"user\",\"content\":\"hello cch=00000\"}],",
      37,
    )
  // The digits Claude Code's XXH64 gives this body; the wire depends on them.
  assert billing_hash(body) == "27b51"
  assert billing_hash(body) == billing_hash_streamed([body])
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 1))
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 7))
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 13))
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 31))
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 32))
  assert billing_hash(body) == billing_hash_streamed(split_every(body, 33))
  assert billing_hash(body)
    == billing_hash_streamed([
      string.slice(body, 0, 31),
      string.drop_start(body, 31),
    ])
  assert billing_hash(body)
    == billing_hash_streamed([
      string.slice(body, 0, 32),
      string.drop_start(body, 32),
    ])
}

fn split_every(text: String, size: Int) -> List(String) {
  case string.code_unit_size(text) <= size {
    True -> [text]
    False -> [
      string.slice(text, 0, size),
      ..split_every(string.drop_start(text, size), size)
    ]
  }
}

/// albedo_http's own tests show that a body goes out on the wire as its
/// materialized bytes; this checks that Claude's are attested over the whole
/// body, stored image included.
pub fn claude_attested_body_digests_the_whole_body_test() -> Nil {
  let image =
    stored_image(
      "image/png",
      string.repeat("ab", 32),
      string.code_unit_size(png),
      fn() { Ok(png) },
      2,
      3,
      24,
    )
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.UserImage("what is this", [image])],
      [],
      None,
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    wire.encode(no_files_home, subscription, limited(request))
  let assert Ok(on_the_wire) = materialize(body)
  assert string.contains(on_the_wire, png)
  let assert Ok(value) = json.parse(on_the_wire, decode.dynamic)
  let assert Ok([billing, _]) =
    decode.run(
      value,
      decode.at(["system"], decode.list(decode.at(["text"], decode.string))),
    )
  let assert [_, hash_with_end] = string.split(billing, "cch=")
  let assert [hash, ""] = string.split(hash_with_end, ";")
  let unsigned = string.replace(on_the_wire, "cch=" <> hash, "cch=00000")
  assert hash == billing_hash(unsigned)
}

pub fn claude_first_user_surrogates_do_not_crash_the_billing_sample_test() -> Nil {
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.User("abcd🚀 let's look at 🌟 and 🎉 together")],
      [],
      None,
      types.defaults,
    )
  let assert Ok(exchange) =
    wire.encode(no_files_home, subscription, limited(request))
  let text = sent(exchange.body)
  let assert Ok(value) = json.parse(text, decode.dynamic)
  let assert Ok([billing, _]) =
    decode.run(
      value,
      decode.at(["system"], decode.list(decode.at(["text"], decode.string))),
    )
  let assert [_, hash_with_end] = string.split(billing, "cch=")
  let assert [hash, ""] = string.split(hash_with_end, ";")
  let unsigned = string.replace(text, "cch=" <> hash, "cch=00000")
  assert hash == billing_hash(unsigned)
}

pub fn claude_token_response_becomes_the_stored_credential_test() -> Nil {
  let assert Ok(value) =
    claude_token(
      "{\"access_token\":\"tok\",\"refresh_token\":\"r\",\"expires_in\":86400}",
    )
  let assert Ok("oauth") = decode.run(value, decode.at(["type"], decode.string))
  let assert Ok("tok") = decode.run(value, decode.at(["access"], decode.string))
  let assert Ok(expires) = decode.run(value, decode.at(["expires"], decode.int))
  assert expires > 0
  let assert Ok(account) =
    decode.run(value, decode.at(["accountId"], decode.string))
  assert string.code_unit_size(account) == 16
}

pub fn claude_billing_hash_matches_reference_vectors_test() -> Nil {
  assert billing_hash("cch=00000") == "a47f7"
  assert billing_hash("{\"messages\":[],\"cch=00000\",\"x\":1}") == "3073d"
  assert billing_hash(
      "x-anthropic-billing-header: cc_version=2.1.158; cc_entrypoint=cli; cch=00000;",
    )
    == "f2b0b"
  assert billing_hash("") == "b46c5"
  assert billing_hash(string.repeat("a", 31)) == "ef013"
  assert billing_hash(string.repeat("a", 32)) == "86567"
  assert billing_hash(string.repeat("a", 33)) == "5bea8"
  assert billing_hash(string.repeat("b", 63)) == "9f9d8"
  assert billing_hash(string.repeat("c", 64)) == "2742b"
  assert billing_hash(string.repeat("d", 65)) == "92299"
  assert billing_hash(string.repeat("0123456789", 100)) == "827e8"
}

fn claude_token(response: String) -> Result(Dynamic, String) {
  use value <- result.try(
    claude_accounts.token(bit_array.from_string(response)),
  )
  json.parse(json.to_string(claude_accounts.encode(value)), decode.dynamic)
  |> result.replace_error("invalid credential")
}

/// The ledger records `wire.cache_marks` as what a Claude request asked to
/// cache; it must name exactly the cache_control markers `encode` sends.
pub fn claude_cache_marks_match_the_encoded_markers_test() -> Nil {
  let requests = [
    types.Request(
      "claude-opus-5-5",
      Some("be brief"),
      [types.User("a"), types.Assistant("b"), types.User("c")],
      [
        types.Tool("read", "read", json.object([]), False),
        types.Tool("bash", "run", json.object([]), False),
      ],
      None,
      types.defaults,
    ),
    types.Request(
      "claude-opus-5-5",
      None,
      [types.User("hi")],
      [],
      None,
      types.defaults,
    ),
    // The start every session shares ends a cached prefix of its own.
    types.Request(
      "claude-opus-5-5",
      Some("shared prompt\n\nworkspace context"),
      [types.User("a")],
      [types.Tool("read", "read", json.object([]), False)],
      None,
      types.Options(..types.defaults, shared_instructions: 13),
    ),
    // A one-off request, such as a summary, asks for no cache write at all.
    types.Request(
      "claude-opus-5-5",
      Some("summarize"),
      [types.User("a"), types.Assistant("b"), types.User("c")],
      [types.Tool("read", "read", json.object([]), False)],
      None,
      types.Options(..types.defaults, cache: False),
    ),
  ]
  use request <- list.each(requests)
  use auth <- list.each([
    subscription,
    wire.ApiKey("sk-ant-test"),
    wire.ApiKey("sk-ant-usr-test"),
  ])
  {
    let assert Ok(albedo_openai.Exchange(body: body, ..)) =
      wire.encode(no_files_home, auth, limited(request))
    let assert Ok(value) = json.parse(sent(body), decode.dynamic)
    // A request without tools sends no tools field at all.
    let markers = fn(field) {
      let assert Ok(blocks) =
        decode.run(
          value,
          decode.optional_field(
            field,
            [],
            decode.list(marker_decoder()),
            decode.success,
          ),
        )
      option.values(blocks)
    }
    let assert Ok(messages) =
      decode.run(
        value,
        decode.at(
          ["messages"],
          decode.list(decode.at(["content"], decode.list(marker_decoder()))),
        ),
      )
    let last_message = list.length(messages) - 1
    let input =
      messages
      |> list.index_map(fn(blocks, at) {
        let last_block = list.length(blocks) - 1
        list.index_map(blocks, fn(ttl, block) {
          case ttl, at == last_message && block == last_block {
            Some(ttl), True -> [
              #(types.InputSpan(list.length(request.input) - 1), ttl),
            ]
            // A marker anywhere but the final block matches no declared mark.
            Some(ttl), False -> [#(types.InputSpan(-1), ttl)]
            None, _ -> []
          }
        })
      })
      |> list.flatten
      |> list.flatten
    let encoded =
      list.flatten([
        list.map(markers("tools"), fn(ttl) { #(types.ToolsSpan, ttl) }),
        case markers("system") {
          [shared, whole] -> [
            #(types.SharedSystemSpan, shared),
            #(types.SystemSpan, whole),
          ]
          others -> list.map(others, fn(ttl) { #(types.SystemSpan, ttl) })
        },
        input,
      ])
    let declared =
      wire.cache_marks(auth, request)
      |> list.map(fn(mark) { #(mark.through, mark.ttl_seconds) })
    assert declared == encoded
    assert { encoded == [] } == !request.options.cache
  }
}

/// Sessions share the start of the system prompt only if it is a block of
/// its own, cut on a character boundary, with the workspace's context after.
pub fn claude_system_prompt_splits_after_the_shared_start_test() -> Nil {
  let shared = "base prompt é"
  let request =
    types.Request(
      "claude-opus-5-5",
      Some(shared <> "\n\nworkspace context"),
      [types.User("a")],
      [],
      None,
      types.Options(
        ..types.defaults,
        shared_instructions: string.code_unit_size(shared),
      ),
    )
  let texts = fn(request) {
    let assert Ok(albedo_openai.Exchange(body: body, ..)) =
      wire.encode(no_files_home, wire.ApiKey("sk-ant-test"), limited(request))
    let assert Ok(value) = json.parse(sent(body), decode.dynamic)
    let assert Ok(texts) =
      decode.run(
        value,
        decode.at(["system"], decode.list(decode.at(["text"], decode.string))),
      )
    list.drop(texts, 1)
  }
  assert texts(request) == [shared, "\n\nworkspace context"]
  // Nothing after the shared start, or no cache write, keeps one block.
  let whole = types.Request(..request, instructions: Some(shared))
  assert texts(whole) == [shared]
  let uncached =
    types.Request(
      ..request,
      options: types.Options(..request.options, cache: False),
    )
  assert texts(uncached) == [shared <> "\n\nworkspace context"]
}

/// A block's cache_control TTL in seconds, when it carries one.
fn marker_decoder() -> decode.Decoder(option.Option(Int)) {
  let ttl = {
    use ttl <- decode.optional_field("ttl", "5m", decode.string)
    decode.success(case ttl {
      "1h" -> 3600
      _ -> 300
    })
  }
  decode.optional_field(
    "cache_control",
    None,
    decode.optional(ttl),
    decode.success,
  )
}

/// A Console key bills per token, so it drops the subscription's billing
/// block, metadata and OAuth shape; `sk-ant-api` keys keep the Claude Code
/// identity while `sk-ant-usr-` subscriber keys omit it.
pub fn claude_api_key_requests_keep_only_the_identity_test() -> Result(
  List(String),
  List(decode.DecodeError),
) {
  let request =
    types.Request(
      "claude-opus-5-5",
      Some("You are albedo."),
      [types.User("hi")],
      [],
      None,
      types.defaults,
    )
  let assert Ok(exchange) =
    wire.encode(no_files_home, wire.ApiKey("sk-ant-test"), limited(request))
  let assert Ok("sk-ant-test") = list.key_find(exchange.headers, "x-api-key")
  let assert Error(Nil) = list.key_find(exchange.headers, "authorization")
  let assert Error(Nil) = list.key_find(exchange.headers, "x-app")
  let assert Ok(betas) = list.key_find(exchange.headers, "anthropic-beta")
  assert !string.contains(betas, "claude-code")
  assert !string.contains(betas, "oauth")
  let text = sent(exchange.body)
  assert !string.contains(text, "cch=")
  let assert Ok(value) = json.parse(text, decode.dynamic)
  let absent = fn(field) {
    decode.run(
      value,
      decode.optional_field(field, True, decode.success(False), decode.success),
    )
  }
  let assert Ok(True) = absent("metadata")
  let assert Ok(usr_exchange) =
    wire.encode(no_files_home, wire.ApiKey("sk-ant-usr-test"), limited(request))
  let usr_text = sent(usr_exchange.body)
  assert !string.contains(usr_text, "Claude Code")
  let assert Ok(usr_value) = json.parse(usr_text, decode.dynamic)
  let assert Ok(["You are albedo."]) =
    decode.run(
      usr_value,
      decode.at(["system"], decode.list(decode.at(["text"], decode.string))),
    )
  let assert Ok([
    "You are Claude Code, Anthropic's official CLI for Claude.",
    "You are albedo.",
  ]) =
    decode.run(
      value,
      decode.at(["system"], decode.list(decode.at(["text"], decode.string))),
    )
}

/// A picture the proxy names by its uploaded file goes as that file, and
/// counting it is refused before any call: Anthropic's count endpoint takes
/// no uploaded file, and there are no bytes to send in its place.
pub fn claude_sends_a_held_picture_by_its_file_id_test() -> Nil {
  let assert Ok(held) = types.held_image("image/png", "file_held", 2, 3, 67)
  let request =
    types.Request(
      "claude-opus-5-5",
      None,
      [types.UserImage("look", [held])],
      [],
      None,
      types.defaults,
    )
  let assert Ok(exchange) =
    wire.encode(no_files_home, wire.ApiKey("sk-ant-test"), limited(request))
  let assert Ok(value) = json.parse(sent(exchange.body), decode.dynamic)
  let source = {
    use kind <- decode.field("type", decode.string)
    case kind {
      "image" ->
        decode.field(
          "source",
          decode.dict(decode.string, decode.string),
          decode.success,
        )
        |> decode.map(Some)
      _ -> decode.success(None)
    }
  }
  let assert Ok([[None, Some(source)]]) =
    decode.run(
      value,
      decode.at(
        ["messages"],
        decode.list(decode.at(["content"], decode.list(source))),
      ),
    )
  assert dict.to_list(source)
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    == [#("file_id", "file_held"), #("type", "file")]
  let assert Error(types.Unsupported(_)) =
    wire.count_body(no_files_home, wire.ApiKey("sk-ant-test"), request)
  Nil
}

fn billing_hash(body: String) -> String {
  billing.hash(<<body:utf8>>)
}

fn billing_hash_streamed(chunks: List(String)) -> String {
  billing.hash_streamed(list.map(chunks, fn(chunk) { <<chunk:utf8>> }))
}

/// The body's bytes on the wire, as text.
fn materialize(body: StringTree) -> Result(String, Nil) {
  case request_body.materialize(body) {
    Ok(bytes) -> bit_array.to_string(bytes)
    Error(_) -> Error(Nil)
  }
}

fn sent(body: StringTree) -> String {
  let assert Ok(text) = materialize(body)
  text
}

fn stored_image(
  mime: String,
  hash: String,
  size: Int,
  read: fn() -> Result(String, Nil),
  width: Int,
  height: Int,
  bytes: Int,
) -> types.Image {
  let assert Ok(image) =
    types.stored_image(mime, hash, size, read, width, height, bytes)
  image
}

fn feed_all(
  reducer: Reducer,
  chunks: List(String),
) -> Result(types.Turn, types.Error) {
  case chunks {
    [] -> Error(types.UnexpectedEnd)
    [chunk, ..rest] -> {
      use #(next, _, turn) <- result.try(reducer.feed(chunk))
      case turn {
        Some(turn) -> Ok(turn)
        None -> feed_all(next, rest)
      }
    }
  }
}

fn list_first(items: List(types.ReplayItem)) -> types.ReplayItem {
  let assert [first, ..] = items
  first
}

// A missing refresh token once crashed background quota enumeration. Calling
// quota directly makes the failure visible instead of leaving it in logs.
pub fn claude_accounts_without_a_refresh_token_stay_enumerable_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"anthropic\":[{\"type\":\"oauth\",\"access\":\"legacy-access\"},{\"type\":\"oauth\",\"access\":\"fresh-access\",\"refresh\":\"r\",\"expires\":4102444800000}]}}",
    )
  let access = decode.at(["access"], decode.string)
  let assert [Ok("legacy-access"), Ok("fresh-access")] =
    list.map(claude_accounts.quota(home), fn(entry) {
      json.parse(json.to_string(entry.1), access)
    })
  scratch.cleanup(root)
}

pub fn malformed_expiry_cannot_authenticate_but_stays_visible_to_quota_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"anthropic\":{\"type\":\"oauth\",\"access\":\"fixture-access\",\"refresh\":\"fixture-refresh\",\"expires\":\"invalid\",\"accountId\":\"fixture-id\"}}}",
    )
  let assert Error(_) = claude_accounts.select(home, "fixture-session", "")
  let assert [#("fixture-id", _)] = claude_accounts.quota(home)
  scratch.cleanup(root)
}

// Claude's fixed authenticated endpoint cannot receive the E2E fixture payloads.
pub fn malformed_stream_diagnostics_preserve_types_without_payloads_test() -> Nil {
  let reducer = wire.reducer("claude-opus-5-5", [])
  let assert Error(types.InvalidEvent(message)) =
    reducer.feed(
      "{\"type\":\"content_block_delta\",\"index\":\"secret-provider-value\",\"delta\":{\"type\":\"text_delta\"}}",
    )
  assert string.contains(message, "$.index")
  assert string.contains(message, "expected Int, found String")
  assert !string.contains(message, "secret-provider-value")
  let assert Error(types.InvalidEvent(message)) =
    reducer.feed("{\"type\":\"secret-provider-value")
  assert string.contains(message, "unexpected end of JSON")
  assert !string.contains(message, "secret-provider-value")
}

/// What `runtime.upstream` hands the wire: a request carrying the model's
/// catalogued output ceiling.
fn limited(request: types.Request) -> types.Request {
  types.Request(
    ..request,
    max_output_tokens: option.or(request.max_output_tokens, Some(64_000)),
  )
}
