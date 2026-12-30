//// A relayed session must use the host’s workspace, tools and saved mode.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/local_agents
import albedo/agent/acp_client/options
import albedo/agent/acp_client/wire
import albedo/support/agent_peer
import albedo/support/scratch
import albedo_model as types
import albedo_sdk/extension.{AgentLaunch}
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

fn profile(directory: String) -> profiles.Provider {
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
      env: [],
      mode: None,
      flavor: profiles.GenericAgent,
      models: ["small"],
      fallback: None,
    )),
    True,
  )
}

fn agents(
  home: String,
  directory: String,
  mode: option.Option(String),
) -> local_agent.Agents {
  let acp =
    extension.Extension(
      "acp",
      "an agent fixture",
      [],
      [
        extension.AgentPlugin(fn(profile) {
          let assert Some(agent) = profile.agent
          let assert [program, ..arguments] = agent.command
          Ok(AgentLaunch(
            executable: program,
            arguments: arguments,
            environment: [#("PEER_DIR", directory)],
            mode: mode,
            flavor: profiles.GenericAgent,
          ))
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let assert Ok(agents) = local_agents.service(home, [acp])
  agents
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

fn started(
  directory: String,
  mode: option.Option(String),
  called: process.Subject(String),
  events: process.Subject(local_agent.Event),
) -> #(local_agent.Agent, String) {
  bridge.publish(43_123)
  let home = scratch.directory("albedo-local-agents-")
  let assert Ok(agent) =
    agents(home, directory, mode).start(
      profile(directory),
      "SYSTEM",
      fn(body) {
        process.send(called, body)
        Ok("served")
      },
      events,
    )
  #(agent, home)
}

pub fn a_relayed_agent_runs_under_the_daemon_with_its_mode_test() -> Nil {
  let directory = scratch.directory("albedo-local-agents-peer-")
  let events = process.new_subject()
  let called = process.new_subject()
  let #(agent, home) = started(directory, Some("plan"), called, events)
  assert agents(home, directory, Some("plan")).models(profile(directory))
    == ["small"]

  let greeting = await(agent.greet())
  assert decode.run(greeting, decode.at(["agentInfo", "name"], decode.string))
    == Ok("peer")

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
  let set = heard(directory, "session/set_config_option", 0)
  assert decode.run(set, decode.at(["configId"], decode.string)) == Ok("mode")
  assert decode.run(set, decode.at(["value"], decode.string)) == Ok("plan")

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
  assert decode.run(await(reply), decode.at(["stopReason"], decode.string))
    == Ok("end_turn")
  let assert Ok(local_agent.Notified("session/update", _)) =
    process.receive(events, 10_000)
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

  let stopped = await(agent.set(session, "thought_level", "high"))
  assert result.is_ok(decode.run(stopped, wire.options()))
  let set = heard(directory, "session/set_config_option", 1)
  assert decode.run(set, decode.at(["configId"], decode.string))
    == Ok("thought_level")
  let assert Ok(outcome) =
    process.receive(agent.set(session, "mode", "refused"), 10_000)
  assert outcome == Error(local_agent.Refused(-32_603, "no such value"))
  assert decode.run(
      await(agent.close(session)),
      decode.dict(decode.string, decode.dynamic),
    )
    == Ok(dict.new())

  // The agent's MCP calls reach the relay until the agent stops.
  let assert [token] = string.split(url, "/mcp/") |> list.drop(1)
  assert bridge.callback(token, "{}") == Ok("served")
  let assert Ok("{}") = process.receive(called, 10_000)
  let down = process.monitor(agent.pid)
  agent.stop()
  let assert Ok(local_agent.Ended(_)) = process.receive(events, 10_000)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(down, fn(_) { Nil })
    |> process.selector_receive(10_000)
  assert bridge.callback(token, "{}") == Error(Nil)
  bridge.clear()
}

pub fn a_profile_without_a_mode_leaves_the_agents_settings_test() -> Nil {
  let directory = scratch.directory("albedo-local-agents-peer-plain-")
  let #(agent, _) =
    started(directory, None, process.new_subject(), process.new_subject())
  let conversation = await(agent.open(False, given("{\"mcpServers\":[]}")))
  let assert Ok(wire.Opened(_, reported)) =
    decode.run(conversation, wire.opened())
  let assert Ok(mode) = options.named(reported, "mode")
  assert mode.current == "default"
  assert !list.contains(
    agent_peer.methods(directory),
    "session/set_config_option",
  )
  agent.stop()
  bridge.clear()
}
