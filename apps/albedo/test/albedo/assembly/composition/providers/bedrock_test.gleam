// Bedrock's request authentication, the Anthropic-shaped request body it
// shares with bedrock-mantle, and the AWS config/credentials file resolution
// have edge cases the shared OpenAI E2E fake cannot exercise through the
// fixed AWS endpoint policy. Native fixtures use temporary files/helpers,
// never real AWS credentials or network.

import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_anthropic/stream as messages_stream
import albedo_env
import albedo_ext_bedrock/aws_profile
import albedo_ext_bedrock/extension
import albedo_ext_bedrock/wire
import albedo_file
import albedo_model as types
import albedo_model/cost
import albedo_model_stream.{type Reducer}
import albedo_openai
import albedo_ports/subprocess
import albedo_protect
import albedo_sdk/extension as harness_extension
import albedo_sdk/key_environment
import albedo_sdk/store
import aws_sigv4
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree

pub fn bedrock_api_selection_is_explicit_and_unknown_apis_fail_test() -> Nil {
  assert extension.validate_api("messages") == Ok(Nil)
  assert extension.validate_api("converse") == Ok(Nil)
  let assert Error(message) = extension.validate_api("converse-stream-typo")
  assert string.contains(message, "messages or converse")
}

// An arbitrary fixed instant; independently cross-checked against the OS
// calendar (`date -u -r 1700000000`), not derived from this code.
const epoch = 1_700_000_000

const runtime_url = "https://bedrock-runtime.us-east-1.amazonaws.com"

fn creds() -> aws_sigv4.Credentials {
  aws_sigv4.Credentials("AKIATEST", "topsecret", None)
}

fn header(headers: List(#(String, String)), name: String) -> String {
  let assert Ok(#(_, value)) = list.find(headers, fn(h) { h.0 == name })
  value
}

fn request(model: String, input: List(types.Input)) -> types.Request {
  types.Request(model, None, input, [], Some(100), types.defaults)
}

fn exchange(
  auth: wire.Auth,
  base_url: String,
  input: List(types.Input),
) -> Result(albedo_openai.Exchange, types.Error) {
  wire.encode(
    auth,
    base_url,
    epoch,
    request("anthropic.claude-sonnet-5", input),
  )
}

fn body(input: List(types.Input)) -> Dynamic {
  let assert Ok(albedo_openai.Exchange(body: body, ..)) =
    exchange(wire.Bearer("key"), runtime_url, input)
  let assert Ok(value) = json.parse(string_tree.to_string(body), decode.dynamic)
  value
}

fn at(value: Dynamic, path: List(String), decoder: decode.Decoder(a)) -> a {
  let assert Ok(found) = decode.run(value, decode.at(path, decoder))
  found
}

pub fn encode_accepts_both_bedrock_endpoints_and_keeps_their_region_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(url: on_runtime, ..)) =
    exchange(wire.Bearer("key"), runtime_url, [types.User("hi")])
  assert on_runtime == runtime_url <> "/anthropic/v1/messages"
  let assert Ok(albedo_openai.Exchange(url: on_mantle, ..)) =
    exchange(wire.Bearer("key"), "https://bedrock-mantle.eu-west-1.api.aws", [
      types.User("hi"),
    ])
  assert on_mantle
    == "https://bedrock-mantle.eu-west-1.api.aws/anthropic/v1/messages"
}

pub fn encode_rejects_models_outside_the_claude_family_test() -> Nil {
  let assert Error(types.InvalidRequest(message)) =
    wire.encode(
      wire.Bearer("key"),
      runtime_url,
      epoch,
      request("meta.llama4-maverick-17b-instruct-v1:0", [types.User("hi")]),
    )
  assert string.contains(message, "Claude")
}

pub fn encode_sends_the_bearer_key_as_x_api_key_and_signs_with_sigv4_otherwise_test() -> Nil {
  let assert Ok(albedo_openai.Exchange(headers: bearer_headers, ..)) =
    exchange(wire.Bearer("my-key"), runtime_url, [types.User("hi")])
  assert header(bearer_headers, "x-api-key") == "my-key"
  assert list.find(bearer_headers, fn(h) { h.0 == "authorization" })
    == Error(Nil)
  let assert Ok(albedo_openai.Exchange(headers: sigv4_headers, ..)) =
    exchange(wire.SigV4(creds()), runtime_url, [types.User("hi")])
  assert string.starts_with(
    header(sigv4_headers, "authorization"),
    "AWS4-HMAC-SHA256",
  )
}

pub fn adjacent_same_role_turns_merge_into_one_message_test() -> Nil {
  let value =
    body([
      types.User("a"),
      types.Assistant("b"),
      types.ToolOutput("call-1", "ok", []),
      types.ToolOutput("call-2", "ok2", []),
    ])
  let assert [first, second, third] =
    at(value, ["messages"], decode.list(decode.dynamic))
  assert at(first, ["role"], decode.string) == "user"
  assert at(second, ["role"], decode.string) == "assistant"
  assert at(third, ["role"], decode.string) == "user"
  let assert [block_one, block_two] =
    at(third, ["content"], decode.list(decode.dynamic))
  assert at(block_one, ["tool_use_id"], decode.string) == "call-1"
  assert at(block_two, ["tool_use_id"], decode.string) == "call-2"
}

pub fn user_image_with_no_caption_carries_no_text_block_test() -> Nil {
  let assert Ok(image) = types.image("image/png", "aGk=", 2, 3, 2)
  let value = body([types.UserImage("", [image])])
  let assert [message] = at(value, ["messages"], decode.list(decode.dynamic))
  let assert [block] = at(message, ["content"], decode.list(decode.dynamic))
  assert at(block, ["type"], decode.string) == "image"
  assert at(block, ["source", "media_type"], decode.string) == "image/png"
}

pub fn replay_keeps_text_and_tool_calls_but_drops_thinking_test() -> Nil {
  let assert Ok(item) =
    json.parse(
      "{\"role\":\"assistant\",\"content\":\"done\",\"reasoning_content\":\"secret thoughts\",\"tool_calls\":[{\"id\":\"call-1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}}]}",
      types.replay_decoder(types.ChatCompletions),
    )
  let value = body([types.User("go"), types.Replay(item)])
  let assert [_, assistant] =
    at(value, ["messages"], decode.list(decode.dynamic))
  let assert [text, call] =
    at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(text, ["text"], decode.string) == "done"
  assert at(call, ["type"], decode.string) == "tool_use"
  assert at(call, ["id"], decode.string) == "call-1"
  assert at(call, ["name"], decode.string) == "bash"
  assert at(call, ["input", "cmd"], decode.string) == "ls"
  let assert Ok(albedo_openai.Exchange(body: raw, ..)) =
    exchange(wire.Bearer("key"), runtime_url, [
      types.User("go"),
      types.Replay(item),
    ])
  assert !string.contains(string_tree.to_string(raw), "secret thoughts")
}

pub fn tool_choice_and_effort_encode_as_documented_fields_test() -> Nil {
  let tool =
    types.Tool(
      "bash",
      "run",
      json.object([#("type", json.string("object"))]),
      False,
    )
  let configured =
    types.Request(
      "anthropic.claude-sonnet-5",
      Some("be nice"),
      [types.User("hi")],
      [tool],
      Some(100),
      types.Options(
        ..types.defaults,
        tool_choice: Some(types.NamedTool("bash")),
        effort: Some(types.High),
      ),
    )
  let assert Ok(albedo_openai.Exchange(body: raw, ..)) =
    wire.encode(wire.Bearer("key"), runtime_url, epoch, configured)
  let assert Ok(value) = json.parse(string_tree.to_string(raw), decode.dynamic)
  assert at(value, ["system"], decode.string) == "be nice"
  assert at(value, ["tool_choice", "type"], decode.string) == "tool"
  assert at(value, ["tool_choice", "name"], decode.string) == "bash"
  assert at(value, ["output_config", "effort"], decode.string) == "high"
  let assert [tool_entry] = at(value, ["tools"], decode.list(decode.dynamic))
  assert at(tool_entry, ["name"], decode.string) == "bash"
}

pub fn tool_schemas_flatten_anthropic_combinators_test() -> Nil {
  let assert Ok(schema) =
    json.parse(
      "{\"oneOf\":[{\"required\":[\"a\"]},{\"required\":[\"b\"]}],\"properties\":{\"a\":{\"type\":\"string\"},\"b\":{\"type\":\"string\"}}}",
      decode.dynamic,
    )
  let tool =
    types.Tool("pick", "pick a or b", types.encode_value(schema), False)
  let configured =
    types.Request(
      "anthropic.claude-sonnet-5",
      None,
      [types.User("hi")],
      [tool],
      Some(100),
      types.defaults,
    )
  let assert Ok(albedo_openai.Exchange(body: raw, ..)) =
    wire.encode(wire.Bearer("key"), runtime_url, epoch, configured)
  let assert Ok(parsed) = json.parse(string_tree.to_string(raw), decode.dynamic)
  let assert [tool_entry] = at(parsed, ["tools"], decode.list(decode.dynamic))
  assert at(tool_entry, ["input_schema", "type"], decode.string) == "object"
  assert result.is_error(decode.run(
    tool_entry,
    decode.at(["input_schema", "oneOf"], decode.dynamic),
  ))
}

fn feed_all(
  state: Reducer,
  chunks: List(String),
) -> Result(types.Turn, types.Error) {
  case chunks {
    [] -> Error(types.UnexpectedEnd)
    [chunk, ..rest] -> {
      use #(next, _, turn) <- result.try(state.feed(chunk))
      case turn {
        Some(turn) -> Ok(turn)
        None -> feed_all(next, rest)
      }
    }
  }
}

pub fn a_bedrock_turn_replays_through_the_messages_reducer_test() -> Nil {
  let chunks = [
    "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"usage\":{\"input_tokens\":5,\"output_tokens\":0}}}",
    "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"pong\"}}",
    "{\"type\":\"content_block_stop\",\"index\":0}",
    "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}",
    "{\"type\":\"message_stop\"}",
  ]
  let assert Ok(turn) =
    feed_all(
      messages_stream.reducer("anthropic.claude-sonnet-5", [], cost.none),
      chunks,
    )
  assert turn.finish == types.Complete
  let assert [item] = turn.output
  let value = body([types.User("ping"), types.Replay(item)])
  let assert [_, assistant] =
    at(value, ["messages"], decode.list(decode.dynamic))
  let assert [text] = at(assistant, ["content"], decode.list(decode.dynamic))
  assert at(text, ["text"], decode.string) == "pong"
}

pub fn parse_section_finds_default_and_named_profile_headers_test() -> Result(
  Dict(String, String),
  Nil,
) {
  let text =
    "[default]\nregion = us-east-1\n\n[profile other]\ncredential_process = /bin/echo hi\n"
  let assert Ok(default_section) = aws_profile.parse_section(text, "default")
  assert dict.get(default_section, "region") == Ok("us-east-1")
  let assert Ok(other) = aws_profile.parse_section(text, "profile other")
  assert dict.get(other, "credential_process") == Ok("/bin/echo hi")
  aws_profile.parse_section(text, "profile missing")
}

pub fn parse_section_keeps_equals_signs_inside_values_test() -> Nil {
  let text = "[default]\naws_session_token = abc=def==\n"
  let assert Ok(section) = aws_profile.parse_section(text, "default")
  assert dict.get(section, "aws_session_token") == Ok("abc=def==")
}

pub fn config_header_only_prefixes_named_profiles_test() -> Nil {
  assert aws_profile.config_header("default") == "default"
  assert aws_profile.config_header("work") == "profile work"
}

pub fn credentials_from_section_names_the_missing_key_test() -> Nil {
  let assert Error(message) =
    aws_profile.credentials_from_section(dict.new(), "work")
  assert string.contains(message, "aws_access_key_id")
  let partial = dict.from_list([#("aws_access_key_id", "ak")])
  let assert Error(message) =
    aws_profile.credentials_from_section(partial, "work")
  assert string.contains(message, "aws_secret_access_key")
  let complete =
    dict.from_list([
      #("aws_access_key_id", "ak"),
      #("aws_secret_access_key", "sk"),
      #("aws_session_token", "tok"),
    ])
  assert aws_profile.credentials_from_section(complete, "work")
    == Ok(aws_sigv4.Credentials("ak", "sk", Some("tok")))
}

pub fn credentials_from_process_output_decodes_the_documented_json_test() -> Nil {
  assert aws_profile.credentials_from_process_output(
      "{\"Version\":1,\"AccessKeyId\":\"AKIATEST\",\"SecretAccessKey\":\"topsecret\",\"SessionToken\":\"tok\"}",
    )
    == Ok(aws_sigv4.Credentials("AKIATEST", "topsecret", Some("tok")))
  let assert Ok(aws_sigv4.Credentials(_, _, None)) =
    aws_profile.credentials_from_process_output(
      "{\"Version\":1,\"AccessKeyId\":\"a\",\"SecretAccessKey\":\"b\"}",
    )
  assert result.is_error(aws_profile.credentials_from_process_output("not json"))
}

pub fn credential_process_argv_preserves_quoted_paths_arguments_and_literal_shell_text_test() -> Nil {
  assert aws_profile.command_argv(
      "\"/opt/my helpers/aws\"\t--name \"team account\" escaped\\ space '' '$HOME;echo'",
    )
    == Ok([
      "/opt/my helpers/aws",
      "--name",
      "team account",
      "escaped space",
      "",
      "$HOME;echo",
    ])
  assert aws_profile.command_argv("helper \"foo\\bar\"")
    == Ok(["helper", "foo\\bar"])
  assert result.is_error(aws_profile.command_argv("helper \"unfinished"))
  assert result.is_error(aws_profile.command_argv("helper trailing\\"))
}

pub fn endpoint_validation_rejects_credential_disclosure_and_malformed_urls_test() -> Nil {
  list.each(
    [
      "http://bedrock-runtime.us-east-1.amazonaws.com",
      "https://bedrock-runtime.us-east-1.attacker.example",
      "https://key@bedrock-runtime.us-east-1.amazonaws.com",
      "https://bedrock-runtime.us-east-1.amazonaws.com:443",
      "https://bedrock-runtime.us-east-1.amazonaws.com/path",
      "https://bedrock-runtime.us-east-1.amazonaws.com?query",
      "https://bedrock-runtime.us-east-1.amazonaws.com#fragment",
      "https://bedrock-runtime..amazonaws.com",
      "https://bedrock-runtime.us-east-1.amazonaws.com:bad",
    ],
    fn(url) {
      assert result.is_error(wire.target(url))
    },
  )
  list.each(
    [
      "https://bedrock-runtime.cn-north-1.amazonaws.com.cn",
      "https://bedrock-runtime.us-gov-west-1.amazonaws.com",
      "https://bedrock-mantle.eu-west-1.api.aws/",
      "https://bedrock-runtime.us-iso-east-1.c2s.ic.gov",
    ],
    fn(url) {
      assert result.is_ok(wire.target(url))
    },
  )
}

// Scoped fixtures exercise the real file/process boundary while restoring
// all changed env; they never read the user's AWS credentials or call a cloud.
pub fn aws_profile_files_helpers_and_environment_regression_test() -> Nil {
  let dir = scratch.directory("albedo-bedrock-")
  let config = albedo_file.join(dir, "config")
  let creds = albedo_file.join(dir, "credentials")
  let changed = [
    #("AWS_PROFILE", "work"),
    #("AWS_CONFIG_FILE", config),
    #("AWS_SHARED_CREDENTIALS_FILE", creds),
    #("BEDROCK_HELPER_TEST", "custom-value"),
    #("AWS_ACCESS_KEY_ID", ""),
    #("AWS_SECRET_ACCESS_KEY", ""),
    #("AWS_SESSION_TOKEN", ""),
    #("AWS_BEARER_TOKEN_BEDROCK", ""),
  ]
  let previous =
    list.map(changed, fn(entry) { #(entry.0, albedo_env.lookup(entry.0)) })
  use <- albedo_protect.finally(after: fn() {
    list.each(previous, fn(entry) {
      case entry.1 {
        None -> albedo_env.unset(entry.0)
        Some(value) -> albedo_env.set(entry.0, value)
      }
    })
    scratch.cleanup(dir)
  })
  list.each(changed, fn(entry) { albedo_env.set(entry.0, entry.1) })
  let write = fn(name, content) {
    let _ = scratch.write(dir, name, content)
    Nil
  }
  let credentials = fn(key, secret, token) {
    Ok(aws_sigv4.Credentials(key, secret, token))
  }
  // Credentials-only named profile; missing config is not a hard gate.
  write(
    "credentials",
    "[work]\naws_access_key_id = shared\naws_secret_access_key = shared-secret\n",
  )
  assert aws_profile.resolve() == credentials("shared", "shared-secret", None)
  // Shared keys outrank config keys; never blend tokens across sources.
  write(
    "config",
    "[profile work]\naws_access_key_id = config\naws_secret_access_key = config-secret\naws_session_token = config-token\n",
  )
  assert aws_profile.resolve() == credentials("shared", "shared-secret", None)
  albedo_file.delete(creds)
  assert aws_profile.resolve()
    == credentials("config", "config-secret", Some("config-token"))
  // Rewrites are read fresh, not cached.
  write(
    "config",
    "[profile work]\naws_access_key_id = refreshed\naws_secret_access_key = new-secret\n",
  )
  assert aws_profile.resolve() == credentials("refreshed", "new-secret", None)
  // A quoted script path/argument and custom environment survive argv parsing.
  let assert Ok(python) = subprocess.on_path("python3")
  let helper =
    scratch.write(
      dir,
      "helper script.py",
      "import os,sys,json\nprint(json.dumps({'AccessKeyId':os.environ['AWS_PROFILE'], 'SecretAccessKey':os.environ['AWS_CONFIG_FILE'], 'SessionToken':os.environ['BEDROCK_HELPER_TEST'] + ':' + sys.argv[1]}))\n",
    )
  write(
    "config",
    "[profile work]\ncredential_process = \""
      <> python
      <> "\" \""
      <> helper
      <> "\" \"team account\"\n",
  )
  assert aws_profile.resolve()
    == credentials("work", config, Some("custom-value:team account"))
  // Existing usage-feed API still strips AWS/custom vars.
  assert subprocess.execute(
      python,
      [
        "-c",
        "import os; print('filtered' if 'AWS_PROFILE' not in os.environ and 'BEDROCK_HELPER_TEST' not in os.environ else 'leaked')",
      ],
      None,
      Some(15_000),
    )
    == #(0, "filtered\n")
  // Failed stdout may contain credentials: never display it.
  write(
    "helper script.py",
    "import sys\nprint('sensitive-secret')\nsys.exit(2)\n",
  )
  assert aws_profile.resolve() == Error("credential_process exited 2")
  // Default credentials-only profile also works.
  albedo_env.set("AWS_PROFILE", "")
  albedo_file.delete(config)
  write(
    "credentials",
    "[default]\naws_access_key_id = default-key\naws_secret_access_key = default-secret\n",
  )
  assert aws_profile.resolve()
    == credentials("default-key", "default-secret", None)
  // One resolved upstream must authenticate anew on each model step.
  write(
    "config.json",
    "{\"providers\":{\"bedrock\":{\"baseUrl\":\"https://bedrock-runtime.us-east-1.amazonaws.com\"}}}",
  )
  reused_upstream_refreshes(dir, fn() { albedo_file.delete(creds) })
  // A partial source fails without borrowing its secret from config.
  albedo_env.set("AWS_PROFILE", "work")
  write("credentials", "[work]\naws_access_key_id = partial\n")
  write("config", "[profile work]\naws_secret_access_key = other-secret\n")
  assert aws_profile.resolve()
    == Error("profile work has no aws_secret_access_key")
}

fn reused_upstream_refreshes(
  home: String,
  remove_credentials: fn() -> Nil,
) -> Nil {
  let assert Ok(provider) =
    list.find_map(extension.extension().plugins, fn(plugin) {
      case plugin {
        harness_extension.ModelProviderPlugin(provider) -> Ok(provider)
        _ -> Error(Nil)
      }
    })
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Some(resolve) = provider.resolve
  let assert Some(Ok(upstream)) =
    resolve(harness_extension.ModelContext(
      home,
      "test-session",
      "bedrock",
      "bedrock",
      "not-claude",
      types.ChatCompletions,
      None,
      None,
      False,
      None,
      key_environment.empty(),
      harness_extension.unscoped(ledger),
    ))
  // Invalid model deliberately stops before HTTP, after authentication.
  let invalid = request("llama", [types.User("hello")])
  let assert Error(types.InvalidRequest(first)) =
    upstream.stream(invalid, fn(_) { types.Continue })
  assert string.contains(first, "Claude models")
  remove_credentials()
  let assert Error(types.InvalidRequest(second)) =
    upstream.stream(invalid, fn(_) { types.Continue })
  assert string.contains(second, "Bedrock credentials missing")
  assert store.close(ledger) == Ok(Nil)
}
