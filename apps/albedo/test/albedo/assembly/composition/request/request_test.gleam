//// Replay must retain foreign fields and reject protocol or image mismatches.
//// Direct inputs cover invalid metadata that daemon admission rejects first.

import albedo_ext_codex/wire as codex_wire
import albedo_ext_github_copilot/wire as copilot_wire
import albedo_ext_mistral/wire as mistral_wire
import albedo_opencode as gateway

import albedo_model as types
import albedo_openai as openai
import albedo_openai/request
import albedo_property
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import qcheck.{type Generator}

fn body(protocol: types.Protocol, request: types.Request) -> String {
  let assert Ok(body) = request.encode(protocol, request)
  string_tree.to_string(body)
}

/// The system prompt reaches a Responses endpoint as a developer message
/// opening the input, never as `instructions`: GPT-6.2 and later place
/// `instructions` after the input, so the prompt would fall outside every
/// cached prefix and be billed in full each turn (#310). The defects:
/// `instructions` sent; the prompt changed, split at the start sessions share,
/// or placed after the history; an empty prompt sent as an empty message; and
/// the history changed. Codex shapes its own fields, and the Copilot and
/// OpenCode encoders filter the shared ones, so each is checked.
pub fn a_responses_system_prompt_opens_the_input_test() -> Nil {
  use #(prompt, shared, history) <- albedo_property.run(200, prompt_case())
  let request =
    types.Request(
      ..openai.request("model", list.map(history, types.User)),
      instructions: prompt,
      options: types.Options(..types.defaults, shared_instructions: shared),
    )
  let users = list.map(history, fn(text) { #("user", text) })
  let expected = case prompt {
    None | Some("") -> users
    Some(text) -> [#("developer", text), ..users]
  }
  let shape = {
    use instructions <- decode.optional_field(
      "instructions",
      None,
      decode.map(decode.string, Some),
    )
    use input <- decode.field(
      "input",
      decode.list({
        use role <- decode.field("role", decode.string)
        use content <- decode.field("content", decode.string)
        decode.success(#(role, content))
      }),
    )
    decode.success(#(instructions, input))
  }
  list.each(
    [
      #("openai", request.encode(types.Responses, _)),
      #("codex", codex_wire.encode("session", types.Responses, _)),
      #("copilot", copilot_wire.encode_openai(types.Responses, _)),
      #("opencode", gateway.encode_openai(types.Responses, _)),
    ],
    fn(encoder) {
      let assert Ok(encoded) = encoder.1(request)
      let assert Ok(#(instructions, input)) =
        json.parse(string_tree.to_string(encoded), shape)
      assert instructions == None as encoder.0
      assert input == expected as encoder.0
    },
  )
  // Chat Completions keeps the whole system prompt in its first message.
  case prompt {
    Some(text) if text != "" -> {
      let assert Ok([first, ..]) =
        json.parse(
          body(types.ChatCompletions, request),
          decode.field(
            "messages",
            decode.list({
              use role <- decode.field("role", decode.string)
              use content <- decode.field("content", decode.string)
              decode.success(#(role, content))
            }),
            decode.success,
          ),
        )
      assert first == #("system", text)
    }
    _ -> Nil
  }
}

/// A prompt, how many of its leading bytes every session shares (past its
/// end too), and a history of user turns.
fn prompt_case() -> Generator(#(Option(String), Int, List(String))) {
  let prompt =
    qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
      #(1, qcheck.return(Some(""))),
      #(
        2,
        qcheck.return(Some(
          "base prompt é\n\n<extension-context>x</extension-context>",
        )),
      ),
      #(3, qcheck.map(qcheck.non_empty_string(), Some)),
    ])
  use prompt <- qcheck.bind(prompt)
  use shared <- qcheck.bind(qcheck.bounded_int(0, 60))
  use history <- qcheck.map(qcheck.generic_list(
    qcheck.non_empty_string(),
    qcheck.bounded_int(0, 3),
  ))
  #(prompt, shared, history)
}

pub fn service_tier_is_encoded_only_when_explicit_for_supported_policies_test() -> Nil {
  let ordinary = openai.request("model", [])
  let assert Ok(Nil) =
    json.parse(body(types.Responses, ordinary), {
      use _ <- decode.field("model", decode.string)
      decode.success(Nil)
    })
  let fast =
    types.Request(
      ..ordinary,
      options: types.Options(..types.defaults, service_tier: Some("priority")),
    )
  let assert Ok("priority") =
    json.parse(body(types.Responses, fast), {
      use tier <- decode.field("service_tier", decode.string)
      decode.success(tier)
    })
  let codex_client =
    codex_wire.client(
      "https://chatgpt.com/backend-api",
      "token",
      "account",
      "session",
    )
  let assert True =
    list.contains(
      codex_wire.headers(codex_client, fast.model, fast.options.service_tier),
      #("x-codex-routing-hint", "model=model;tier=priority"),
    )
  let assert True =
    list.contains(
      codex_wire.headers(
        codex_client,
        ordinary.model,
        ordinary.options.service_tier,
      ),
      #("x-codex-routing-hint", "model=model"),
    )
  let assert Ok("priority") =
    json.parse(
      string_tree.to_string(result.unwrap(
        codex_wire.encode("session", types.Responses, fast),
        string_tree.from_string(""),
      )),
      {
        use tier <- decode.field("service_tier", decode.string)
        decode.success(tier)
      },
    )
  list.each(
    [
      gateway.encode_openai,
      fn(protocol, request) {
        mistral_wire.encode("session", protocol, request)
      },
    ],
    fn(encode) {
      let assert Ok(None) =
        json.parse(
          string_tree.to_string(result.unwrap(
            encode(types.ChatCompletions, fast),
            string_tree.from_string(""),
          )),
          {
            use _ <- decode.field("model", decode.string)
            use service_tier <- decode.optional_field(
              "service_tier",
              None,
              decode.optional(decode.string),
            )
            decode.success(service_tier)
          },
        )
      Nil
    },
  )
  Nil
}

pub fn codex_blue_wire_is_explicit_and_independent_of_fast_test() -> Nil {
  let ordinary = openai.request("canonical-model", [])
  let encoded = fn(request) {
    string_tree.to_string(result.unwrap(
      codex_wire.encode("session", types.Responses, request),
      string_tree.from_string(""),
    ))
  }
  let assert Ok(None) =
    json.parse(encoded(ordinary), {
      use _ <- decode.field("model", decode.string)
      use programs <- decode.optional_field(
        "access_programs",
        None,
        decode.optional(decode.dynamic),
      )
      decode.success(programs)
    })
  let blue =
    types.Request(
      ..ordinary,
      options: types.Options(
        ..types.defaults,
        cyber_access: Some("daybreak_blue"),
        service_tier: Some("priority"),
      ),
    )
  let assert Ok(#("canonical-model", "daybreak_blue", "priority")) =
    json.parse(encoded(blue), {
      use model <- decode.field("model", decode.string)
      use cyber <- decode.then(decode.at(
        ["access_programs", "cyber"],
        decode.string,
      ))
      use tier <- decode.field("service_tier", decode.string)
      decode.success(#(model, cyber, tier))
    })
  Nil
}

pub fn replay_preserves_unknown_fields_and_refuses_other_protocol_test() -> Result(
  string_tree.StringTree,
  types.Error,
) {
  let assert Ok(item) =
    json.parse(
      "{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\",\"future\":{\"x\":1}}",
      types.replay_decoder(types.Responses),
    )
  let request = openai.request("model", [types.Replay(item)])
  let encoded = body(types.Responses, request)
  assert json.parse(
      encoded,
      decode.at(["input"], decode.list(decode.at(["future", "x"], decode.int))),
    )
    == Ok([1])
  let assert Error(types.InvalidRequest(_)) =
    request.encode(types.ChatCompletions, request)
}

pub fn validates_image_metadata_bounds_test() -> Result(
  types.Image,
  types.Error,
) {
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/gif", "aGVsbG8=", 2, 3, 5)
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/png", "aGVsbG8=", 10_000, 5000, 5)
  let assert Error(types.InvalidRequest(_)) =
    types.image("image/png", "aGVsbG8=", 2, 3, types.max_image_bytes + 1)
}

// Persisting a valid image must not reinterpret its padded base64 length as
// the decoded file length. Stored payloads remain lazy during validation.
pub fn inline_and_stored_images_have_the_same_size_contract_test() -> Nil {
  list.each(
    [
      types.max_image_bytes - 1,
      types.max_image_bytes,
      types.max_image_bytes + 1,
    ],
    fn(bytes) {
      let encoded_size = 4 * { { bytes + 2 } / 3 }
      let data = string.repeat("A", encoded_size)
      let inline = types.image("image/png", data, 2, 3, bytes)
      let stored =
        types.stored_image(
          "image/png",
          "hash",
          encoded_size,
          fn() { panic as "metadata validation read a stored payload" },
          2,
          3,
          bytes,
        )
      assert result.map(inline, types.image_meta)
        == result.map(stored, types.image_meta)
      assert result.is_ok(inline) == { bytes <= types.max_image_bytes }
    },
  )
}
