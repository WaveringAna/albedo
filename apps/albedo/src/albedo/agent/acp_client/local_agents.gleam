//// An editor can supply a prompt, but not its own command, cwd or MCP URL.

import albedo/agent/acp_client/agent_file
import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/offers
import albedo/agent/acp_client/options
import albedo/agent/acp_client/wire
import albedo_bytes/ids
import albedo_bytes/term
import albedo_file
import albedo_sdk/extension
import albedo_sdk/local_agent
import albedo_sdk/profiles
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

const conversation_wait_ms = 120_000

const option_wait_ms = 30_000

pub fn service(
  home: String,
  active: List(extension.Extension),
) -> Result(local_agent.Agents, String) {
  use launch <- result.map(
    extension.agent_launch(active, "acp") |> option.to_result("ACP is disabled"),
  )
  local_agent.Agents(
    models(home, _),
    fn(profile, instructions, callbacks, events) {
      start(home, launch, profile, instructions, callbacks, events)
    },
  )
}

fn models(home: String, profile: profiles.Provider) -> List(String) {
  case profile.agent {
    None -> []
    Some(agent) ->
      case offers.read(home, profile.name, agent.command) {
        Some(known) -> list.map(known.models, fn(model) { model.value })
        None -> list.unique([profile.model, ..agent.models])
      }
  }
}

type Running {
  Running(
    cwd: String,
    link: connection.Connection,
    url: String,
    mode: option.Option(String),
  )
}

fn start(
  home: String,
  launch: fn(profiles.Provider) -> Result(extension.AgentLaunch, String),
  profile: profiles.Provider,
  instructions: String,
  callbacks: fn(String) -> Result(String, Nil),
  events: process.Subject(local_agent.Event),
) -> Result(local_agent.Agent, String) {
  use local <- result.try(launch(profile))
  let cwd = albedo_file.join(home, "acp/proxy")
  let token = "relay-" <> ids.random_hex(16)
  use url <- result.try(
    bridge.address(token) |> result.replace_error("no agent MCP listener"),
  )
  use _ <- result.try(
    albedo_file.ensure_directory(cwd)
    |> result.map_error(fn(failed) {
      "could not create " <> cwd <> ": " <> albedo_file.describe(failed.reason)
    }),
  )
  use arguments <- result.try(agent_file.arguments(
    home,
    local.flavor,
    local.arguments,
    instructions,
  ))
  use link <- result.try(
    connection.start_reported(
      connection.Launch(local.executable, arguments, local.environment, cwd),
      process.self(),
      fn(event) { process.send(events, told(event)) },
    ),
  )
  bridge.forward(token, callbacks)
  // A relay that dies without `stop` must not keep its address.
  let owner = process.self()
  let _watcher =
    process.spawn_unlinked(fn() {
      let down = process.monitor(owner)
      let _exit =
        process.new_selector()
        |> process.select_specific_monitor(down, fn(_) { Nil })
        |> process.selector_receive_forever()
      bridge.disconnect(token)
    })
  let running = Running(cwd, link, url, local.mode)
  Ok(
    local_agent.Agent(
      pid: connection.pid(link),
      greet: fn() { ask(running, wire.initialize_method, wire.initialize("1")) },
      open: fn(python, params) { open(running, python, params) },
      close: fn(session) {
        ask(running, wire.close_method, wire.close_session(session))
      },
      prompt: fn(session, steering, params) {
        prompt(running, session, steering, params)
      },
      set: fn(session, option, value) {
        ask(
          running,
          wire.set_option_method,
          wire.set_option(session, option, value),
        )
      },
      cancel: fn(session) {
        connection.notify(link, wire.cancel_method, wire.cancel(session))
      },
      answer: fn(id, choice) { answer(link, id, choice) },
      stop: fn() {
        bridge.disconnect(token)
        connection.close(link)
      },
    ),
  )
}

fn told(event: connection.Event) -> local_agent.Event {
  case event {
    connection.Notified(method, params) -> local_agent.Notified(method, params)
    connection.Requested(jsonrpc.NumberId(id), method, params) ->
      local_agent.Requested(local_agent.NumberId(id), method, params)
    connection.Requested(jsonrpc.TextId(id), method, params) ->
      local_agent.Requested(local_agent.TextId(id), method, params)
    connection.Ended(reason) -> local_agent.Ended(reason)
  }
}

fn lost(failure: connection.Failure) -> local_agent.Failure {
  case failure {
    connection.Refused(rejection) ->
      local_agent.Refused(rejection.code, rejection.message)
    connection.Gone(reason) -> local_agent.Gone(reason)
    connection.TimedOut -> local_agent.TimedOut
  }
}

fn ask(running: Running, method: String, params: Json) -> local_agent.Reply {
  let reply = process.new_subject()
  connection.call_answered(running.link, method, params, fn(outcome) {
    process.send(reply, result.map_error(outcome, lost))
  })
  reply
}

fn wait(
  reply: local_agent.Reply,
  timeout_ms: Int,
) -> Result(Dynamic, local_agent.Failure) {
  case process.receive(reply, timeout_ms) {
    Ok(outcome) -> outcome
    Error(Nil) -> Error(local_agent.TimedOut)
  }
}

/// A process of its own waits for the reply, as the caller reads events.
fn open(running: Running, python: Bool, params: Dynamic) -> local_agent.Reply {
  let reply = process.new_subject()
  let _opener =
    process.spawn_unlinked(fn() {
      process.send(reply, opened(running, python, params))
    })
  reply
}

fn opened(
  running: Running,
  python: Bool,
  params: Dynamic,
) -> Result(Dynamic, local_agent.Failure) {
  let append =
    decode.run(
      params,
      decode.at(
        ["_meta", "antigravity", "systemPrompt", "append"],
        decode.string,
      ),
    )
    |> option.from_result
  let servers = case python {
    True -> [wire.HttpMcp(agent_file.server, running.url, [])]
    False -> []
  }
  use value <- result.try(wait(
    ask(
      running,
      wire.new_session_method,
      wire.new_session(running.cwd, servers, append),
    ),
    conversation_wait_ms,
  ))
  case running.mode {
    None -> Ok(value)
    Some(mode) -> held(running, value, mode)
  }
}

fn held(
  running: Running,
  value: Dynamic,
  mode: String,
) -> Result(Dynamic, local_agent.Failure) {
  case decode.run(value, wire.opened()) {
    Error(_) ->
      Error(local_agent.Gone("the agent's conversation could not be read"))
    Ok(wire.Opened(session, reported)) ->
      case options.changes(reported, [options.Wanted("mode", mode, True)]) {
        [] -> Ok(value)
        [#(key, name), ..] -> {
          use set <- result.try(wait(
            ask(
              running,
              wire.set_option_method,
              wire.set_option(session, key, name),
            ),
            option_wait_ms,
          ))
          Ok(configured(value, set))
        }
      }
  }
}

fn configured(opened: Dynamic, result: Dynamic) -> Dynamic {
  let fields = fn(value: Dynamic) -> dict.Dict(String, Dynamic) {
    decode.run(value, decode.dict(decode.string, decode.dynamic))
    |> result.unwrap(dict.new())
  }
  case dict.get(fields(result), "configOptions") {
    Ok(options) ->
      opened
      |> fields
      |> dict.insert("configOptions", options)
      |> term.to_dynamic
    Error(_) -> opened
  }
}

fn prompt(
  running: Running,
  session: String,
  steering: Bool,
  params: Dynamic,
) -> Result(local_agent.Reply, Nil) {
  use blocks <- result.try(
    decode.run(params, decode.at(["prompt"], decode.list(block())))
    |> result.replace_error(Nil),
  )
  let method = case steering {
    True -> wire.steering_method
    False -> wire.prompt_method
  }
  Ok(ask(running, method, wire.prompt(session, blocks)))
}

fn block() -> decode.Decoder(wire.Block) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "text" -> decode.at(["text"], decode.string) |> decode.map(wire.Text)
    "image" | "audio" -> {
      use mime <- decode.field("mimeType", decode.string)
      use data <- decode.field("data", decode.string)
      decode.success(case kind {
        "audio" -> wire.Audio(mime, data)
        _ -> wire.Image(mime, data)
      })
    }
    "resource" -> decode.at(["resource"], embedded())
    _ -> decode.failure(wire.Text(""), "an inline prompt block")
  }
}

fn embedded() -> decode.Decoder(wire.Block) {
  use uri <- decode.field("uri", decode.string)
  use mime <- decode.field("mimeType", decode.string)
  use data <- decode.field("blob", decode.string)
  let invalid = decode.failure(wire.Text(""), "an inline resource")
  case uri {
    "file:///clip." <> suffix -> {
      use <- bool.guard(!list.contains(["mp4", "webm"], suffix), invalid)
      decode.success(wire.Embedded("clip." <> suffix, mime, data))
    }
    _ -> invalid
  }
}

fn answer(
  link: connection.Connection,
  id: local_agent.Id,
  choice: local_agent.Choice,
) -> Nil {
  let id = case id {
    local_agent.NumberId(number) -> jsonrpc.NumberId(number)
    local_agent.TextId(text) -> jsonrpc.TextId(text)
  }
  case choice {
    local_agent.Chosen(option) ->
      connection.answer(link, id, wire.selected(option))
    local_agent.Cancelled -> connection.answer(link, id, wire.cancelled())
    local_agent.NotSupported ->
      connection.refuse(link, id, jsonrpc.method_not_found, "not supported")
  }
}
