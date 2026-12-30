import albedo_bytes/ids
import albedo_env
import albedo_ext_openai/extension
import albedo_file
import albedo_http/body as request_body
import albedo_model as types
import albedo_openai
import albedo_openai/request as wire
import albedo_openai/request_coding
import albedo_protect
import gleam/bit_array
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const fireworks = "https://api.fireworks.ai/inference/v1"

pub fn fireworks_responses_bodies_go_out_gzipped_test() -> Nil {
  use base <- list.each([fireworks, fireworks <> "/"])
  assert coding(types.Responses, base, []) == Some("gzip")
}

pub fn a_gzipped_body_decodes_to_the_plain_request_with_its_tool_calls_test() -> Nil {
  let request = tool_request()
  let assert Ok(plain) = wire.encode(types.Responses, request)
  let client = albedo_openai.client(types.Responses, fireworks, "")
  let assert Ok(body) =
    extension.encoder(client, [], request_coding.none())(
      types.Responses,
      request,
    )
  let assert #(Some("gzip"), sent) = request_body.encode(body)
  let assert Ok(sent) = request_body.materialize(sent)
  assert gunzip(sent) == bit_array.from_string(string_tree.to_string(plain))
}

pub fn another_screenshot_keeps_the_fireworks_request_prefix_test() -> Nil {
  let mib = 1_048_576
  let payload = string.repeat("A", mib + 1024)
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      "frame",
      string.code_unit_size(payload),
      fn() { Ok(payload) },
      8,
      8,
      700,
    )
  let frame = types.UserImage("screenshot", [image])
  let inputs = list.repeat(frame, 32)
  let sent = fn(base, input) {
    let client = albedo_openai.client(types.Responses, base, "")
    let encode = extension.encoder(client, [], request_coding.none())
    let assert Ok(body) =
      encode(types.Responses, albedo_openai.request("vision", input))
    let assert #(None, plain) = request_body.encode(body)
    let assert Ok(bytes) = request_body.materialize(plain)
    let assert Ok(text) = bit_array.to_string(bytes)
    text
  }
  assert string.code_unit_size(sent("https://example.com/v1", inputs))
    > 32 * mib
  let first = sent(fireworks, inputs)
  let next = sent(fireworks, list.append(inputs, [frame]))
  let assert Ok(#(prefix, _)) = string.split_once(first, "],\"store\":")
  let stable = string.starts_with(next, prefix <> ",")
  assert stable
  assert string.code_unit_size(first) > 28 * mib
  assert string.code_unit_size(first) < 29 * mib
  assert string.code_unit_size(next) <= 32 * mib
}

pub fn only_the_exact_fireworks_root_is_gzipped_test() -> Nil {
  use base <- list.each([
    "http://api.fireworks.ai/inference/v1",
    "https://api.fireworks.ai/inference/v1//",
    "https://api.fireworks.ai/inference/v1?x=1",
    "https://api.fireworks.ai/inference/v1.evil",
    "https://api.fireworks.ai/inference",
    "https://api.fireworks.ai/v1",
    "https://api.fireworks.ai.evil/inference/v1",
    "https://evil.api.fireworks.ai/inference/v1",
    "https://user@api.fireworks.ai/inference/v1",
    "https://api.fireworks.ai:443/inference/v1",
    "https://API.FIREWORKS.AI/inference/v1",
    "https://example.com/inference/v1",
  ])
  assert coding(types.Responses, base, []) == None
}

pub fn fireworks_chat_completions_stay_plain_test() -> Nil {
  assert coding(types.ChatCompletions, fireworks, []) == None
}

pub fn a_profile_content_encoding_keeps_its_own_body_test() -> Nil {
  use base <- list.each([fireworks, "https://api.openai.com/v1"])
  use name <- list.each(["content-encoding", "Content-Encoding"])
  assert coding(types.Responses, base, [#(name, "identity")]) == None
}

pub fn a_base_url_opted_in_gets_its_coding_on_either_protocol_test() -> Nil {
  let proxy = "http://127.0.0.1:8080/v1"
  use protocol <- list.each([types.Responses, types.ChatCompletions])
  assert opted(protocol, proxy, [#(proxy, "zstd")], []) == Some("zstd")
  assert opted(protocol, proxy, [#(proxy <> "/", "gzip")], []) == Some("gzip")
  assert opted(protocol, "http://127.0.0.1:8081/v1", [#(proxy, "zstd")], [])
    == None
}

pub fn an_opted_in_coding_replaces_the_known_one_test() -> Nil {
  assert opted(types.Responses, fireworks, [#(fireworks, "zstd")], [])
    == Some("zstd")
}

pub fn a_profile_content_encoding_wins_over_an_opted_in_coding_test() -> Nil {
  let proxy = "http://127.0.0.1:8080/v1"
  assert opted(types.ChatCompletions, proxy, [#(proxy, "zstd")], [
      #("Content-Encoding", "identity"),
    ])
    == None
}

pub fn openai_responses_keep_zstd_test() -> Nil {
  assert coding(types.Responses, "https://api.openai.com/v1", [])
    == Some("zstd")
  assert coding(types.ChatCompletions, "https://api.openai.com/v1", []) == None
}

pub fn config_decoder_reads_request_encodings_test() -> Nil {
  let raw = "{\"requestEncodings\":{\"http://127.0.0.1:8080/v1\":\"zstd\"}}"
  let assert Ok(config) = json.parse(raw, extension.config_decoder())
  assert config.request_encodings
    == dict.from_list([#("http://127.0.0.1:8080/v1", "zstd")])
  let assert Ok(missing) = json.parse("{}", extension.config_decoder())
  assert missing.request_encodings == dict.new()
}

/// Whatever the endpoint, a compatible profile keeps nothing there: only the
/// albedo-proxy provider asks a server to store a conversation.
pub fn no_endpoint_is_asked_to_store_a_conversation_test() -> Nil {
  use base_url <- list.each([
    "https://api.openai.com/v1",
    "https://openrouter.ai/api/v1",
    "http://127.0.0.1:4318/v1",
  ])
  let client = albedo_openai.client(types.Responses, base_url, "")
  let encoded = fn(thread) {
    let request = tool_request()
    let options = types.Options(..request.options, thread:)
    // A content-encoding of the profile's own leaves the body readable.
    let assert Ok(body) =
      extension.encoder(
        client,
        [#("content-encoding", "identity")],
        request_coding.none(),
      )(types.Responses, types.Request(..request, options:))
    string_tree.to_string(body)
  }
  let plain = encoded(option.None)
  assert string.contains(plain, "\"store\":false")
  assert encoded(Some(types.StartThread)) == plain
  assert encoded(Some(types.ContinueThread("resp_1"))) == plain
}

pub fn prepare_request_sends_reasoning_effort_from_model_facts_test() -> Nil {
  use home <- with_home
  let openwebui = "https://openwebui.narwhal-snapper.ts.net/api"
  let facts =
    "{\"version\":1,\"entries\":[{\"id\":\"mistral-gufo\",\"match\":{\"extension\":\"openai\",\"host\":\"openwebui.narwhal-snapper.ts.net\",\"model\":\"Mistral-5-Nano-Gufo\"},\"reasoning\":{\"efforts\":[\"low\",\"high\",\"max\"],\"default\":\"high\"}}]}"
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "model-facts.json"),
      bit_array.from_string(facts),
    )

  let chat_client = albedo_openai.client(types.ChatCompletions, openwebui, "")
  let encode_chat = fn(model, effort) {
    let base = albedo_openai.request(model, [types.User("hi")])
    let request =
      types.Request(
        ..base,
        options: types.Options(..base.options, effort: Some(effort)),
      )
    let assert Ok(prepared) =
      extension.prepare_request(chat_client, request, False)
    let assert Ok(body) = wire.encode(types.ChatCompletions, prepared)
    #(prepared.options.effort, string_tree.to_string(body))
  }

  let #(low_effort, low_body) = encode_chat("Mistral-5-Nano-Gufo", types.Low)
  assert low_effort == Some(types.Low)
  assert string.contains(low_body, "\"reasoning_effort\":\"low\"")

  let #(high_effort, high_body) = encode_chat("Mistral-5-Nano-Gufo", types.High)
  assert high_effort == Some(types.High)
  assert string.contains(high_body, "\"reasoning_effort\":\"high\"")

  let #(max_effort, max_body) = encode_chat("Mistral-5-Nano-Gufo", types.Max)
  assert max_effort == Some(types.Max)
  assert string.contains(max_body, "\"reasoning_effort\":\"max\"")

  // Unlisted medium steps down to nearest lower offered effort (low).
  let #(med_effort, med_body) = encode_chat("Mistral-5-Nano-Gufo", types.Medium)
  assert med_effort == Some(types.Low)
  assert string.contains(med_body, "\"reasoning_effort\":\"low\"")

  // Responses API encodes the same model-facts effort under reasoning.effort.
  let responses_client = albedo_openai.client(types.Responses, openwebui, "")
  let base = albedo_openai.request("Mistral-5-Nano-Gufo", [types.User("hi")])
  let req =
    types.Request(
      ..base,
      options: types.Options(..base.options, effort: Some(types.High)),
    )
  let assert Ok(prepared_responses) =
    extension.prepare_request(responses_client, req, False)
  let assert Ok(responses_body) =
    wire.encode(types.Responses, prepared_responses)
  assert string.contains(
    string_tree.to_string(responses_body),
    "\"reasoning\":{\"effort\":\"high\"}",
  )

  // Model absent from catalog and model-facts still omits reasoning_effort.
  let #(unknown_effort, unknown_body) =
    encode_chat("Unlisted-Local", types.High)
  assert unknown_effort == None
  assert !string.contains(unknown_body, "reasoning_effort")
}

fn with_home(body: fn(String) -> a) -> a {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-ext-openai-facts-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(run: fn() { body(home) }, after: fn() {
    case previous {
      Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

fn coding(
  protocol: types.Protocol,
  base_url: String,
  custom: List(#(String, String)),
) -> option.Option(String) {
  opted(protocol, base_url, [], custom)
}

fn opted(
  protocol: types.Protocol,
  base_url: String,
  saved: List(#(String, String)),
  custom: List(#(String, String)),
) -> option.Option(String) {
  let assert Ok(codings) = request_coding.parse(dict.from_list(saved))
  let client = albedo_openai.client(protocol, base_url, "")
  let request = albedo_openai.request("m", [types.User("hi")])
  let assert Ok(body) =
    extension.encoder(client, custom, codings)(protocol, request)
  request_body.encode(body).0
}

fn tool_request() -> types.Request {
  let assert Ok(call) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string("call_1")),
        #("name", json.string("run")),
        #("arguments", json.string("{\"cmd\":\"ls\"}")),
      ]),
    )
  types.Request(
    "accounts/fireworks/models/kimi-k2",
    Some("be brief"),
    [
      types.User("list the files"),
      types.Replay(call),
      types.ToolOutput("call_1", "README.md\nsrc", []),
    ],
    [
      types.Tool(
        "run",
        "runs a command",
        json.object([#("type", json.string("object"))]),
        False,
      ),
    ],
    None,
    types.defaults,
  )
}

@external(erlang, "zlib", "gunzip")
fn gunzip(bytes: BitArray) -> BitArray
