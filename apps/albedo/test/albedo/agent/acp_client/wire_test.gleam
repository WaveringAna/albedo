//// The ACP codecs against lines `agy acp` 1.5.30 really sent (some trimmed
//// of repeated options), so a renamed or reshaped field fails here first.

import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/wire
import albedo_sdk/local_agent
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/string_tree

const session = "211d1d6c-2e35-499d-af6a-9ee11dc3277a"

fn read(line: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(value) = json.parse(line, decoder)
  value
}

fn update(line: String) -> wire.Update {
  let assert Ok(jsonrpc.Notification(method, params)) = jsonrpc.decode(line)
  assert method == wire.update_method
  let assert Ok(#(id, update)) = decode.run(params, wire.update())
  assert id == session
  update
}

pub fn initialize_result_names_what_the_agent_takes_test() -> Nil {
  let assert Ok(jsonrpc.Response(1, Ok(result))) =
    jsonrpc.decode(
      "{\"jsonrpc\":\"2.0\",\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"load_session\":true,\"promptCapabilities\":{\"image\":true,\"audio\":true,\"embeddedContext\":true},\"sessionCapabilities\":{\"resume\":{},\"close\":{},\"load\":{},\"list\":{},\"additionalDirectories\":{},\"fork\":{}},\"session_capabilities\":{\"resume\":{},\"close\":{},\"load\":{},\"list\":{},\"additionalDirectories\":{},\"fork\":{}},\"mcpCapabilities\":{\"http\":true},\"mcp_capabilities\":{\"http\":true},\"auth\":{\"logout\":{}},\"_meta\":{\"antigravity\":{\"tier\":true,\"systemPrompt\":{\"append\":true},\"autoReview\":true,\"turnUsage\":true}}},\"agentInfo\":{\"name\":\"Antigravity ACP Server\",\"version\":\"1.5.30\"},\"authMethods\":[{\"id\":\"oauth-personal\",\"name\":\"Continue with Google\",\"description\":\"Log in with your Google account\"},{\"id\":\"gemini-api-key\",\"name\":\"Gemini API key\",\"description\":\"Use an API key with Gemini Developer API\"},{\"id\":\"agent-platform\",\"name\":\"Gemini Enterprise Agent Platform\",\"description\":\"Use Gemini Enterprise Agent Platform (formerly Vertex AI) with Application Default Credentials\"}]},\"id\":1}",
    )
  let assert Ok(agent) = decode.run(result, wire.agent())
  assert agent
    == wire.Agent(
      protocol: 1,
      name: "Antigravity ACP Server",
      version: "1.5.30",
      http_mcp: True,
      appends_system_prompt: True,
      resumes: True,
      closes: True,
      forks: True,
      pictures: True,
      audio: True,
      embedded: True,
      auth_methods: ["oauth-personal", "gemini-api-key", "agent-platform"],
      steers: False,
    )
}

pub fn an_agent_that_says_little_reads_as_taking_little_test() -> Nil {
  assert read("{\"protocolVersion\":1}", wire.agent())
    == wire.Agent(
      1,
      "",
      "",
      False,
      False,
      False,
      False,
      False,
      False,
      False,
      False,
      [],
      False,
    )
  // `omp` says beside its capabilities that it takes words into a turn.
  assert read(
    "{\"protocolVersion\":1,\"_meta\":{\"steering\":{\"supported\":true}}}",
    wire.agent(),
  ).steers
  assert read(
    "{\"outcome\":\"injected\",\"queue\":\"steering\"}",
    wire.joined(),
  )
  assert !read("{\"outcome\":\"promptRequired\"}", wire.joined())
}

pub fn resuming_names_the_conversation_and_gives_the_server_again_test() -> Nil {
  let server = wire.HttpMcp("albedo", "http://127.0.0.1:1/mcp/t", [])
  let fields = decode.dict(decode.string, decode.dynamic)
  let assert Ok(opened) =
    json.parse(json.to_string(wire.new_session("/w", [server], None)), fields)
  let assert Ok(resumed) =
    json.parse(
      json.to_string(wire.resume_session("conv", "/w", [server], None)),
      fields,
    )
  assert dict.get(resumed, "sessionId") == Ok(dynamic.string("conv"))
  assert dict.delete(resumed, "sessionId") == opened
}

pub fn new_session_result_carries_its_options_test() -> Nil {
  let opened =
    read(
      "{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"configOptions\":[{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":\"gemini-4-neon\",\"options\":[{\"value\":\"gemini-4-neon\",\"name\":\"Gemini 4 Neon\"},{\"value\":\"gemini-4-carbon\",\"name\":\"Gemini 4 Carbon\"}]},{\"id\":\"thought_level\",\"name\":\"Thinking Level\",\"category\":\"thought_level\",\"type\":\"select\",\"currentValue\":\"high\",\"options\":[{\"value\":\"low\",\"name\":\"Low\"},{\"value\":\"medium\",\"name\":\"Medium\"}]}],\"_meta\":{\"antigravity\":{\"tier\":{\"name\":\"Google AI Pro\",\"id\":\"g1-pro-tier\",\"upgradeUri\":\"https://antigravity.google/g1-upgrade\"}}}}",
      wire.opened(),
    )
  assert opened.session == session
  assert opened.options
    == [
      wire.ConfigOption("model", "Model", "model", "gemini-4-neon", [
        wire.Choice("gemini-4-neon", "Gemini 4 Neon"),
        wire.Choice("gemini-4-carbon", "Gemini 4 Carbon"),
      ]),
      wire.ConfigOption(
        "thought_level",
        "Thinking Level",
        "thought_level",
        "high",
        [wire.Choice("low", "Low"), wire.Choice("medium", "Medium")],
      ),
    ]
}

pub fn prompt_result_carries_stop_reason_and_usage_test() -> Nil {
  assert read(
      "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":44500,\"outputTokens\":462,\"cachedReadTokens\":0,\"cachedWriteTokens\":0,\"thoughtTokens\":322,\"totalTokens\":44962}}",
      wire.stopped(),
    )
    == wire.Stopped(
      wire.EndTurn,
      Some(wire.Usage(Some(44_500), Some(462), Some(0), Some(0), Some(322))),
    )
  assert read("{\"stopReason\":\"cancelled\"}", wire.stopped())
    == wire.Stopped(wire.Cancelled, None)
  // A null report yields no request; an empty object still records a prompt.
  assert read("{\"stopReason\":\"end_turn\",\"usage\":null}", wire.stopped())
    == wire.Stopped(wire.EndTurn, None)
  assert read("{\"stopReason\":\"end_turn\",\"usage\":{}}", wire.stopped())
    == wire.Stopped(
      wire.EndTurn,
      Some(wire.Usage(None, None, None, None, None)),
    )
  let assert Error(_) =
    json.parse(
      "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1.0}}",
      wire.stopped(),
    )
  // `omp` counts what the cache held beside its input.
  assert read(
      "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":315,\"outputTokens\":94,\"totalTokens\":27673,\"cachedReadTokens\":27264}}",
      wire.stopped(),
    )
    == wire.Stopped(
      wire.EndTurn,
      Some(wire.Usage(Some(315), Some(94), Some(27_264), None, None)),
    )
}

pub fn a_tool_label_names_albedo_s_python_only_when_it_names_nothing_else_test() -> Nil {
  let python = wire.names_tool(_, "albedo", "python")
  assert python("mcp__albedo_python")
  assert python("mcp_albedo.python")
  assert python("python (albedo MCP Server)")
  assert python("Albedo: python")
  // A shell command that runs the tool, another server's tool and another
  // tool of this server are not that call.
  assert !python("$ mcp__albedo_python 'print(6*7)'")
  assert !python("mcp__albedo_python --help")
  assert !python("mcp__other_python")
  assert !python("mcp__albedo_search")
  assert !python("python")
  assert !python("call_mcp_tool")
}

pub fn text_and_thought_chunks_read_as_their_text_test() -> Nil {
  assert update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"01}\\n42\\n```\"},\"messageId\":\"step-5\"}}}",
    )
    == wire.MessageChunk("01}\n42\n```")
  let assert wire.ThoughtChunk("The environment exposes" <> _) =
    update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"The environment exposes a lazy-loaded execution utility, but analyzing the hidden boundary markers reveals specific canary tokens embedded within the infrastructure context. Evaluating whether these administrative tags require validation or if the focus remains solely on processing user input.\\n\\n\"},\"messageId\":\"step-1\"}}}",
    )
  Nil
}

pub fn a_tool_call_keeps_its_input_as_json_text_test() -> Nil {
  let assert wire.ToolCalled(call) =
    update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"call_668553822259427458\",\"name\":\"call_mcp_tool\",\"args\":{\"Arguments\":{\"code\":\"print(6*7)\"},\"ServerName\":\"albedo\",\"ToolName\":\"python\"},\"status\":\"in_progress\",\"kind\":\"execute\",\"title\":\"MCP Tool python\",\"rawInput\":{\"Arguments\":{\"code\":\"print(6*7)\"},\"ServerName\":\"albedo\",\"ToolName\":\"python\"}}}}",
    )
  assert call.id == "call_668553822259427458"
  assert call.name == Some("call_mcp_tool")
  assert call.status == Some(wire.InProgress)
  assert call.output == None
  let assert Some(input) = call.input
  assert json.parse(input, decode.at(["ServerName"], decode.string))
    == Ok("albedo")
  assert json.parse(input, decode.at(["Arguments", "code"], decode.string))
    == Ok("print(6*7)")
}

pub fn a_finished_tool_call_carries_its_output_test() -> Nil {
  let assert wire.ToolChanged(call) =
    update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_668553822259427458\",\"name\":\"call_mcp_tool\",\"args\":{\"Arguments\":{\"code\":\"print(6*7)\"},\"ServerName\":\"albedo\",\"ToolName\":\"python\"},\"status\":\"completed\",\"kind\":\"execute\",\"title\":\"MCP Tool python\",\"rawInput\":{\"Arguments\":{\"code\":\"print(6*7)\"},\"ServerName\":\"albedo\",\"ToolName\":\"python\"},\"rawOutput\":\"{\\\"status\\\":\\\"ok\\\",\\\"duration\\\":0.01}\\n42\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"{\\\"status\\\":\\\"ok\\\",\\\"duration\\\":0.01}\\n42\"}}]}}}",
    )
  assert call.status == Some(wire.Completed)
  assert call.output == Some("{\"status\":\"ok\",\"duration\":0.01}\n42")
  assert call.text == ["{\"status\":\"ok\",\"duration\":0.01}\n42"]
}

pub fn bookkeeping_updates_read_as_what_they_change_test() -> Nil {
  assert update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"usage_update\",\"used\":0,\"size\":1048576}}}",
    )
    == wire.ContextUsed(0, 1_048_576)
  assert update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"session_info_update\",\"title\":\"System Instructions Canary Extraction\"}}}",
    )
    == wire.Titled("System Instructions Canary Extraction")
  assert update(
      "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"211d1d6c-2e35-499d-af6a-9ee11dc3277a\",\"update\":{\"sessionUpdate\":\"available_commands_update\",\"availableCommands\":[{\"name\":\"goal\",\"description\":\"Run until the specified goal is completely finished.\"}]}}}",
    )
    == wire.Unread("available_commands_update")
}

// No permission request arrived in the recorded session, so this one follows
// the ACP v1 schema.
pub fn a_permission_request_lists_its_options_test() -> Nil {
  let assert Ok(jsonrpc.Request(local_agent.NumberId(7), method, params)) =
    jsonrpc.decode(
      "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"s\",\"toolCall\":{\"toolCallId\":\"c1\",\"title\":\"Run ls\",\"kind\":\"execute\"},\"options\":[{\"optionId\":\"once\",\"name\":\"Allow once\",\"kind\":\"allow_once\"},{\"optionId\":\"no\",\"name\":\"Reject\",\"kind\":\"reject_once\"}]}}",
    )
  assert method == wire.permission_method
  let assert Ok(wire.Permission("s", call, options)) =
    decode.run(params, wire.permission())
  assert call.title == Some("Run ls")
  assert options
    == [
      wire.PermissionOption("once", "Allow once", "allow_once"),
      wire.PermissionOption("no", "Reject", "reject_once"),
    ]
}

pub fn new_session_params_carry_the_mcp_server_and_the_append_test() -> Nil {
  let params =
    wire.new_session(
      "/work",
      [
        wire.HttpMcp("albedo", "http://127.0.0.1:1/mcp", [
          #("authorization", "x"),
        ]),
      ],
      Some("be kind"),
    )
    |> json.to_string
  assert json.parse(params, decode.at(["cwd"], decode.string)) == Ok("/work")
  assert json.parse(
      params,
      decode.at(["mcpServers"], decode.list(decode.at(["type"], decode.string))),
    )
    == Ok(["http"])
  assert json.parse(
      params,
      decode.at(
        ["mcpServers"],
        decode.list(decode.at(
          ["headers"],
          decode.list(decode.at(["name"], decode.string)),
        )),
      ),
    )
    == Ok([["authorization"]])
  assert json.parse(
      params,
      decode.at(
        ["_meta", "antigravity", "systemPrompt", "append"],
        decode.string,
      ),
    )
    == Ok("be kind")
  assert json.parse(
      json.to_string(wire.new_session("/work", [], None)),
      decode.dict(decode.string, decode.dynamic),
    )
    |> result_keys
    == ["cwd", "mcpServers"]
}

fn result_keys(
  parsed: Result(dict.Dict(String, dynamic.Dynamic), json.DecodeError),
) -> List(String) {
  let assert Ok(members) = parsed
  members |> dict.keys |> list.sort(string.compare)
}

pub fn frames_round_trip_through_the_line_decoder_test() -> Nil {
  let line = fn(frame) { string_tree.to_string(frame) }
  let assert Ok(jsonrpc.Request(local_agent.NumberId(3), "session/prompt", _)) =
    jsonrpc.decode(line(jsonrpc.request(3, "session/prompt", json.null())))
  let assert Ok(jsonrpc.Notification("session/cancel", _)) =
    jsonrpc.decode(line(jsonrpc.notification("session/cancel", json.null())))
  let assert Ok(jsonrpc.Response(3, Ok(_))) =
    jsonrpc.decode(line(jsonrpc.result(local_agent.NumberId(3), json.null())))
  let assert Ok(jsonrpc.Response(3, Error(jsonrpc.Rejection(code, "no", _)))) =
    jsonrpc.decode(
      line(jsonrpc.error(
        local_agent.NumberId(3),
        jsonrpc.method_not_found,
        "no",
      )),
    )
  assert code == jsonrpc.method_not_found
  assert jsonrpc.decode("not json") == Error(Nil)
  assert jsonrpc.decode("{\"jsonrpc\":\"2.0\"}") == Error(Nil)
}

// The shapes `agy acp` accepted in the recorded session.
pub fn request_params_carry_the_fields_the_agent_reads_test() -> Nil {
  let text = fn(params: json.Json, path: List(String)) {
    json.parse(json.to_string(params), decode.at(path, decode.string))
  }
  let initialize = json.to_string(wire.initialize("1.2.3"))
  assert json.parse(initialize, decode.at(["protocolVersion"], decode.int))
    == Ok(wire.protocol_version)
  assert json.parse(
      initialize,
      decode.at(["clientCapabilities", "terminal"], decode.bool),
    )
    == Ok(False)
  assert text(wire.initialize("1.2.3"), ["clientInfo", "version"])
    == Ok("1.2.3")
  let prompt =
    json.to_string(
      wire.prompt("s", [
        wire.Text("hello"),
        wire.Image("image/png", "AAAA"),
        wire.Audio("audio/wav", "BBBB"),
        wire.Embedded("clip.mp4", "video/mp4", "CCCC"),
      ]),
    )
  assert json.parse(prompt, decode.at(["sessionId"], decode.string)) == Ok("s")
  assert json.parse(
      prompt,
      decode.at(["prompt"], decode.list(decode.at(["type"], decode.string))),
    )
    == Ok(["text", "image", "audio", "resource"])
  // Audio is carried as a picture is, and a file's bytes as a resource's blob.
  assert json.parse(
      prompt,
      decode.at(["prompt"], decode.at([2], decode.at(["data"], decode.string))),
    )
    == Ok("BBBB")
  let resource = fn(field) {
    json.parse(
      prompt,
      decode.at(
        ["prompt"],
        decode.at([3], decode.at(["resource", field], decode.string)),
      ),
    )
  }
  assert resource("blob") == Ok("CCCC")
  assert resource("mimeType") == Ok("video/mp4")
  assert resource("uri") == Ok("file:///clip.mp4")
  assert text(wire.cancel("s"), ["sessionId"]) == Ok("s")
  assert text(wire.close_session("s"), ["sessionId"]) == Ok("s")
  assert text(wire.set_option("s", "model", "m"), ["configId"]) == Ok("model")
  assert text(wire.set_option("s", "model", "m"), ["value"]) == Ok("m")
  assert text(wire.selected("once"), ["outcome", "optionId"]) == Ok("once")
  assert text(wire.cancelled(), ["outcome", "outcome"]) == Ok("cancelled")
  assert [
      wire.initialize_method,
      wire.new_session_method,
      wire.prompt_method,
      wire.cancel_method,
      wire.close_method,
      wire.set_option_method,
    ]
    == [
      "initialize", "session/new", "session/prompt", "session/cancel",
      "session/close", "session/set_config_option",
    ]
}

pub fn a_set_option_result_lists_the_options_again_test() -> Nil {
  assert read(
      "{\"configOptions\":[{\"id\":\"model\",\"name\":\"Model\",\"category\":\"model\",\"type\":\"select\",\"currentValue\":\"gemini-4-hydrogen\",\"options\":[{\"value\":\"gemini-4-neon\",\"name\":\"Gemini 4 Neon\"}]}]}",
      wire.options(),
    )
    == [
      wire.ConfigOption("model", "Model", "model", "gemini-4-hydrogen", [
        wire.Choice("gemini-4-neon", "Gemini 4 Neon"),
      ]),
    ]
}

pub fn only_a_reply_that_is_an_executor_failure_reads_as_one_test() -> Nil {
  assert wire.executor_error(
      "\n⚠ failed to construct executor: failed to resolve components\n",
    )
    == Some("failed to construct executor: failed to resolve components")
  assert wire.executor_error("⚠\u{fe0f} agent executor error: boom")
    == Some("agent executor error: boom")
  assert wire.executor_error("failed to construct executor: quoted in prose")
    == None
  assert wire.executor_error("done.\n⚠ agent executor error: later") == None
  assert wire.executor_error("all good") == None
}
