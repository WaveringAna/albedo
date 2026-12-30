import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/local_agents
import albedo/agent/acp_client/options
import albedo/agent/acp_client/wire
import albedo/support/agent_peer
import albedo/support/scratch
import albedo_ext_acp
import albedo_model as types
import albedo_sdk/local_agent
import albedo_sdk/profiles
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

fn started(
  home: String,
  directory: String,
  mode: option.Option(String),
) -> local_agent.Agent {
  bridge.publish(43_123)
  let provider =
    profiles.Provider(
      "peer",
      "acp",
      "small",
      types.Responses,
      None,
      None,
      None,
      None,
      None,
      Some(profiles.Agent(
        command: agent_peer.command(directory),
        env: [#("PEER_DIR", profiles.Literal(directory))],
        mode: mode,
        flavor: profiles.GenericAgent,
        models: ["small"],
        fallback: None,
      )),
      True,
    )
  let assert Ok(agents) =
    local_agents.service(home, [albedo_ext_acp.extension()])
  let assert Ok(agent) =
    agents.start(
      provider,
      "SYSTEM",
      fn(body) { Ok(body) },
      process.new_subject(),
    )
  agent
}

fn await(reply: local_agent.Reply) -> dynamic.Dynamic {
  let assert Ok(Ok(value)) = process.receive(reply, 10_000)
  value
}

fn given(text: String) -> dynamic.Dynamic {
  json.parse(text, decode.dynamic) |> result.unwrap(dynamic.nil())
}

fn heard(directory: String, method: String, nth: Int) -> dynamic.Dynamic {
  let matching =
    agent_peer.heard(directory)
    |> list.filter(fn(message) { message.0 == method })
  let assert Ok(#(_, params)) = matching |> list.drop(nth) |> list.first
  params
}

pub fn a_relayed_agent_uses_the_hosts_workspace_tools_and_mode_test() -> Nil {
  let home = scratch.directory("albedo-local-agents-")
  let directory = scratch.directory("albedo-local-agents-peer-")
  let agent = started(home, directory, Some("plan"))

  // The editor's workspace, tools and extras stay its own.
  let opened =
    given(
      "{\"cwd\":\"/editor\",\"mcpServers\":[{\"command\":\"x\"}],\"fast\":true,\"_meta\":{\"antigravity\":{\"systemPrompt\":{\"append\":\"more\"}}}}",
    )
  let conversation = await(agent.open(True, opened))
  let assert Ok(wire.Opened(session, reported)) =
    decode.run(conversation, wire.opened())
  let assert Ok(mode) = options.named(reported, "mode")
  assert mode.current == "plan"
  let new = heard(directory, "session/new", 0)
  assert decode.run(new, decode.at(["cwd"], decode.string))
    == Ok(home <> "/acp/proxy")
  assert result.is_error(decode.run(new, decode.at(["fast"], decode.bool)))
  let assert Ok([url]) =
    decode.run(
      new,
      decode.at(["mcpServers"], decode.list(decode.at(["url"], decode.string))),
    )
  assert string.contains(url, "/mcp/relay-")
  assert decode.run(
      new,
      decode.at(
        ["_meta", "antigravity", "systemPrompt", "append"],
        decode.string,
      ),
    )
    == Ok("more")

  // A conversation without the python tool gets no MCP server.
  let aside = await(agent.open(False, given("{\"mcpServers\":[]}")))
  let assert Ok(other) =
    decode.run(aside, decode.at(["sessionId"], decode.string))
  assert other != session
  assert decode.run(
      heard(directory, "session/new", 1),
      decode.at(["mcpServers"], decode.list(decode.dynamic)),
    )
    == Ok([])

  // A prompt is read and written again: nothing else rides along.
  let assert Ok(reply) =
    agent.prompt(
      session,
      False,
      given("{\"prompt\":[{\"type\":\"text\",\"text\":\"hello\",\"extra\":1}]}"),
    )
  let _ = await(reply)
  let assert Ok([block]) =
    decode.run(
      heard(directory, "session/prompt", 0),
      decode.at(
        ["prompt"],
        decode.list(decode.dict(decode.string, decode.dynamic)),
      ),
    )
  assert dict.size(block) == 2
  assert dict.has_key(block, "type") && dict.has_key(block, "text")
  let assert Error(Nil) =
    agent.prompt(session, True, given("{\"prompt\":[{\"type\":\"file\"}]}"))

  let assert Ok(outcome) =
    process.receive(agent.set(session, "mode", "refused"), 10_000)
  assert outcome == Error(local_agent.Refused(-32_603, "no such value"))
  assert decode.run(
      await(agent.close(session)),
      decode.dict(decode.string, decode.dynamic),
    )
    == Ok(dict.new())

  let assert [token] = string.split(url, "/mcp/") |> list.drop(1)
  assert bridge.callback(token, "{}") == Ok("{}")
  agent.stop()
  assert bridge.callback(token, "{}") == Error(Nil)
  bridge.clear()
}

pub fn a_profile_without_a_mode_leaves_the_agents_settings_test() -> Nil {
  let home = scratch.directory("albedo-local-agents-")
  let directory = scratch.directory("albedo-local-agents-peer-")
  let agent = started(home, directory, None)
  let _ = await(agent.open(False, given("{\"mcpServers\":[]}")))
  assert !list.contains(
    agent_peer.methods(directory),
    "session/set_config_option",
  )
  agent.stop()
  bridge.clear()
}
