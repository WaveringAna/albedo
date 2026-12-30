import albedo/agent/acp_client/relay/wire as relay
import albedo/agent/acp_client/wire
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}

pub fn only_the_host_supplies_the_workspace_and_mcp_server_test() -> Nil {
  let request =
    "{\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/peer\",\"mcpServers\":[true],\"_meta\":{\"extra\":true}}}"
  let read = relay.message("/host", "loopback", [])
  let assert Ok(relay.Call(1, "session/new", params, relay.Open(True))) =
    json.parse(request, read)
  let expected =
    wire.new_session("/host", [wire.HttpMcp("albedo", "loopback", [])], None)
  assert json.to_string(params) == json.to_string(expected)
  let assert Error(_) =
    json.parse(
      "{\"id\":2,\"method\":\"session/new\",\"params\":{\"mcpServers\":[{\"command\":\"x\"}]}}",
      read,
    )
  Nil
}

pub fn a_key_cannot_resume_or_change_mode_or_switch_conversations_test() -> Nil {
  let read = relay.message("/host", "loopback", ["own"])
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
  let assert Ok(relay.Cancel("own")) =
    json.parse(
      "{\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"own\"}}",
      read,
    )
  Nil
}

pub fn greeting_offers_no_login_or_resume_test() -> Nil {
  let assert Ok(value) =
    json.parse(
      "{\"protocolVersion\":1,\"authMethods\":[{\"id\":\"login\"}],\"agentCapabilities\":{\"sessionCapabilities\":{\"close\":{},\"resume\":{},\"fork\":{}}}}",
      decode.dynamic,
    )
  let assert Ok(agent) =
    json.parse(json.to_string(relay.greeting(value)), wire.agent())
  assert agent.auth_methods == []
  assert agent.closes && !agent.resumes && !agent.forks
}
