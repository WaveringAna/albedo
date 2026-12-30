import albedo_ext_proxy/relay_wire as relay
import albedo_sdk/local_agent
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

pub fn a_session_new_passes_its_params_and_whether_the_editor_has_tools_test() -> Nil {
  let read = relay.message([])
  let assert Ok(relay.Call(1, relay.Open(True), params)) =
    json.parse(
      "{\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/peer\",\"mcpServers\":[true],\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"more\"}}}}}",
      read,
    )
  // The daemon keeps the system prompt and supplies the rest.
  assert decode.run(
      params,
      decode.at(
        ["_meta", "antigravity", "systemPrompt", "append"],
        decode.string,
      ),
    )
    == Ok("more")
  let assert Ok(relay.Call(2, relay.Open(False), _)) =
    json.parse(
      "{\"id\":2,\"method\":\"session/new\",\"params\":{\"mcpServers\":[]}}",
      read,
    )
  let assert Error(_) =
    json.parse(
      "{\"id\":3,\"method\":\"session/new\",\"params\":{\"mcpServers\":[{\"command\":\"x\"}]}}",
      read,
    )
  Nil
}

pub fn a_key_cannot_resume_or_change_mode_or_switch_conversations_test() -> Nil {
  let read = relay.message(["own"])
  list.each(
    [
      "authenticate",
      "session/resume",
      "session/load",
      "session/fork",
      "session/set_config_option",
    ],
    fn(method) {
      let assert Error(_) =
        json.parse(
          "{\"id\":2,\"method\":\""
            <> method
            <> "\",\"params\":{\"sessionId\":\"own\",\"configId\":\"mode\",\"value\":\"auto\"}}",
          read,
        )
      Nil
    },
  )
  let assert Error(_) =
    json.parse(
      "{\"id\":3,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"other\",\"prompt\":[]}}",
      read,
    )
  let assert Ok(relay.Call(4, relay.Set("own", "thinking", "high"), _)) =
    json.parse(
      "{\"id\":4,\"method\":\"session/set_config_option\",\"params\":{\"sessionId\":\"own\",\"configId\":\"thinking\",\"value\":\"high\"}}",
      read,
    )
  let assert Ok(relay.Cancel("own")) =
    json.parse(
      "{\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"own\"}}",
      read,
    )
  let assert Ok(relay.Answer(
    local_agent.TextId("q1"),
    local_agent.Chosen("plan"),
  )) =
    json.parse(
      "{\"id\":\"q1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"plan\"}}}",
      read,
    )
  Nil
}

pub fn greeting_offers_no_login_or_resume_test() -> Nil {
  let assert Ok(value) =
    json.parse(
      "{\"protocolVersion\":1,\"authMethods\":[{\"id\":\"login\"}],\"agentCapabilities\":{\"loadSession\":{},\"sessionCapabilities\":{\"close\":{},\"resume\":{},\"fork\":{}}}}",
      decode.dynamic,
    )
  let shown = fn() {
    json.parse(json.to_string(relay.greeting(value)), fields())
    |> result.unwrap(dict.new())
  }
  let capabilities =
    shown()
    |> dict.get("agentCapabilities")
    |> result.unwrap(dynamic.nil())
    |> decode.run(fields())
    |> result.unwrap(dict.new())
  assert !dict.has_key(shown(), "authMethods")
  assert !dict.has_key(capabilities, "loadSession")
  let assert ["close"] =
    capabilities
    |> dict.get("sessionCapabilities")
    |> result.unwrap(dynamic.nil())
    |> decode.run(fields())
    |> result.unwrap(dict.new())
    |> dict.to_list
    |> list.map(fn(entry) { entry.0 })
  Nil
}

fn fields() -> decode.Decoder(dict.Dict(String, dynamic.Dynamic)) {
  decode.dict(decode.string, decode.dynamic)
}
