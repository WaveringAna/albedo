import albedo/agent/acp_client/agent_file
import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/jsonrpc
import albedo/agent/acp_client/offers
import albedo/agent/acp_client/options
import albedo/agent/acp_client/relay/wire
import albedo/agent/acp_client/wire as acp
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_json
import albedo_sdk/extension
import albedo_sdk/profiles
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree
import mist

pub fn service(
  home: String,
  active: List(extension.Extension),
) -> Result(extension.AgentRelay, String) {
  use launch <- result.map(
    extension.agent_launch(active, "acp") |> option.to_result("ACP is disabled"),
  )
  extension.AgentRelay(models(home, _), fn(shared, live) {
    mist.websocket(
      live,
      fn(state, event, socket) {
        case state, event {
          Waiting(subject), mist.Text(text) ->
            start(home, shared, launch, subject, text)
          Running(running), _ -> handle(running, event, socket)
          _, _ -> mist.stop()
        }
      },
      init,
      close,
    )
  })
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

type State {
  Waiting(Subject(Event))
  Running(Agent)
}

type Event {
  Expired
  Lost
  Report(connection.Event)
  Reply(Int, wire.Effect, Result(Dynamic, connection.Failure))
  Mcp(String, Subject(String))
}

type Agent {
  Agent(
    link: connection.Connection,
    allowed: fn() -> Bool,
    mode: option.Option(String),
    cwd: String,
    token: String,
    url: String,
    base: process.Selector(Event),
    pending: Dict(Int, #(wire.Effect, connection.Reply)),
    main: option.Option(String),
    callbacks: Dict(Int, Subject(String)),
    asides: List(String),
  )
}

fn init(
  _: mist.WebsocketConnection,
) -> #(State, option.Option(process.Selector(Event))) {
  let subject = process.new_subject()
  let _timer = albedo_clock.send_after(subject, 15_000, Expired)
  #(Waiting(subject), Some(process.new_selector() |> process.select(subject)))
}

fn close(state: State) -> Nil {
  case state {
    Waiting(_) -> Nil
    Running(agent) -> {
      bridge.disconnect(agent.token)
      connection.close(agent.link)
    }
  }
}

fn start(
  home: String,
  shared: fn(String) -> Bool,
  launch: fn(profiles.Provider) -> Result(extension.AgentLaunch, String),
  subject: Subject(Event),
  text: String,
) -> mist.Next(State, Event) {
  let hello = {
    use name <- decode.field("profile", decode.string)
    use flavor <- decode.field("flavor", decode.string)
    use instructions <- decode.field("instructions", decode.string)
    decode.success(#(name, flavor, instructions))
  }
  let cwd = albedo_file.join(home, "acp/proxy")
  let token = "relay-" <> ids.random_hex(16)
  let events = process.new_subject()
  let opened = {
    use <- bool.guard(
      string.code_unit_size(text) > connection.line_cap_bytes,
      Error(Nil),
    )
    use #(name, flavor, instructions) <- result.try(
      json.parse(text, hello) |> result.replace_error(Nil),
    )
    use <- bool.guard(!shared(name), Error(Nil))
    use profile <- result.try(
      profiles.named(home, name) |> result.replace_error(Nil),
    )
    use <- bool.guard(profile.extension != "acp" || !profile.chat, Error(Nil))
    use local <- result.try(launch(profile) |> result.replace_error(Nil))
    use <- bool.guard(
      option.unwrap(profiles.agent_flavor_name(local.flavor), "generic")
        != flavor,
      Error(Nil),
    )
    use url <- result.try(bridge.address(token))
    use _ <- result.try(
      albedo_file.ensure_directory(cwd) |> result.replace_error(Nil),
    )
    use args <- result.try(
      agent_file.arguments(home, local.flavor, local.arguments, instructions)
      |> result.replace_error(Nil),
    )
    let run = connection.Launch(local.executable, args, local.environment, cwd)
    use link <- result.map(
      connection.start(run, process.self(), events) |> result.replace_error(Nil),
    )
    #(link, url, local.mode, fn() {
      shared(name) && profiles.named(home, name) == Ok(profile)
    })
  }
  case opened {
    Error(_) -> mist.stop()
    Ok(#(link, url, mode, allowed)) -> {
      let base =
        process.new_selector()
        |> process.select(subject)
        |> process.select_map(events, Report)
        |> process.select_specific_monitor(
          process.monitor(connection.pid(link)),
          fn(_) { Lost },
        )
      let owner = process.self()
      bridge.forward(token, callback(owner, subject, _))
      next(
        Agent(
          link,
          allowed,
          mode,
          cwd,
          token,
          url,
          base,
          dict.new(),
          None,
          dict.new(),
          [],
        ),
      )
    }
  }
}

fn next(agent: Agent) -> mist.Next(State, Event) {
  let selector =
    dict.fold(agent.pending, agent.base, fn(selector, id, pending) {
      process.select_map(selector, pending.1, Reply(id, pending.0, _))
    })
  mist.continue(Running(agent)) |> mist.with_selector(selector)
}

fn send(
  agent: Agent,
  socket: mist.WebsocketConnection,
  frame: string_tree.StringTree,
) -> mist.Next(State, Event) {
  let text = string_tree.to_string(frame)
  case
    string.code_unit_size(text) <= connection.line_cap_bytes
    && result.is_ok(mist.send_text_frame(socket, text))
  {
    True -> next(agent)
    False -> mist.stop()
  }
}

fn handle(
  agent: Agent,
  event: mist.WebsocketMessage(Event),
  socket: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case event {
    mist.Text(text) -> {
      use <- bool.lazy_guard(
        string.code_unit_size(text) > connection.line_cap_bytes,
        mist.stop,
      )
      case
        json.parse(
          text,
          wire.message(
            agent.cwd,
            agent.url,
            list.append(option.values([agent.main]), agent.asides),
          ),
        )
      {
        Error(_) -> mist.stop()
        Ok(message) -> client(agent, message)
      }
    }
    mist.Custom(Report(connection.Notified(method, params))) ->
      send(
        agent,
        socket,
        jsonrpc.notification(method, albedo_json.to_json(params)),
      )
    mist.Custom(Report(connection.Requested(id, method, params))) ->
      send(
        agent,
        socket,
        json.object([
          #("jsonrpc", json.string("2.0")),
          #("method", json.string(method)),
          #("id", jsonrpc.encode_id(id)),
          #("params", albedo_json.to_json(params)),
        ])
          |> json.to_string_tree,
      )
    mist.Custom(Reply(id, effect, answer)) ->
      replied(
        Agent(..agent, pending: dict.delete(agent.pending, id)),
        socket,
        id,
        effect,
        answer,
      )
    mist.Custom(Mcp(body, reply)) -> {
      use <- bool.lazy_guard(dict.size(agent.callbacks) >= 16, mist.stop)
      let id = ids.unique_int()
      let callbacks = dict.insert(agent.callbacks, id, reply)
      send(
        Agent(..agent, callbacks:),
        socket,
        json.object([#("mcp", json.int(id)), #("body", json.string(body))])
          |> json.to_string_tree,
      )
    }
    mist.Custom(Expired) -> mist.continue(Running(agent))
    _ -> mist.stop()
  }
}

fn client(agent: Agent, message: wire.Message) -> mist.Next(State, Event) {
  case message {
    wire.Callback(id, body) -> {
      case dict.get(agent.callbacks, id) {
        Error(_) -> mist.stop()
        Ok(reply) -> {
          process.send(reply, body)
          next(Agent(..agent, callbacks: dict.delete(agent.callbacks, id)))
        }
      }
    }
    wire.Call(id, method, params, effect) -> {
      use <- bool.lazy_guard(
        dict.size(agent.pending) >= 64 || dict.has_key(agent.pending, id),
        mist.stop,
      )
      use <- bool.lazy_guard(
        method == "session/prompt" && !agent.allowed(),
        mist.stop,
      )
      request(agent, id, method, params, effect)
    }
    wire.Cancel(session) -> {
      connection.notify(agent.link, acp.cancel_method, acp.cancel(session))
      next(agent)
    }
    wire.Answer(id, response) -> {
      case response {
        Ok(value) -> connection.answer(agent.link, id, value)
        Error(_) ->
          connection.refuse(
            agent.link,
            id,
            jsonrpc.method_not_found,
            "not supported",
          )
      }
      next(agent)
    }
  }
}

fn request(
  agent: Agent,
  id: Int,
  method: String,
  params: json.Json,
  effect: wire.Effect,
) -> mist.Next(State, Event) {
  let reply = connection.call(agent.link, method, params)
  next(
    Agent(..agent, pending: dict.insert(agent.pending, id, #(effect, reply))),
  )
}

fn replied(
  agent: Agent,
  socket: mist.WebsocketConnection,
  id: Int,
  effect: wire.Effect,
  answer: Result(Dynamic, connection.Failure),
) -> mist.Next(State, Event) {
  let numbered = jsonrpc.NumberId(id)
  case answer {
    Error(connection.Refused(error)) ->
      send(agent, socket, jsonrpc.error(numbered, error.code, error.message))
    Error(_) -> mist.stop()
    Ok(value) ->
      case effect {
        wire.Open(main) -> opened(agent, socket, id, main, value, agent.mode)
        wire.SettingMode(main, original) ->
          opened(
            agent,
            socket,
            id,
            main,
            wire.configured(original, value),
            None,
          )
        wire.Greeting ->
          send(agent, socket, jsonrpc.result(numbered, wire.greeting(value)))
        wire.Close(session) ->
          send(
            closed(agent, session),
            socket,
            jsonrpc.result(numbered, albedo_json.to_json(value)),
          )
        wire.Ordinary ->
          send(
            agent,
            socket,
            jsonrpc.result(numbered, albedo_json.to_json(value)),
          )
      }
  }
}

fn closed(agent: Agent, session: String) -> Agent {
  case agent.main == Some(session) {
    True -> Agent(..agent, main: None)
    False ->
      Agent(
        ..agent,
        asides: list.filter(agent.asides, fn(id) { id != session }),
      )
  }
}

fn opened(
  agent: Agent,
  socket: mist.WebsocketConnection,
  id: Int,
  main: Bool,
  value: Dynamic,
  mode: option.Option(String),
) -> mist.Next(State, Event) {
  case decode.run(value, acp.opened()) {
    Error(_) -> mist.stop()
    Ok(acp.Opened(session, reported)) -> {
      let wanted =
        option.map(mode, fn(name) { options.Wanted("mode", name, True) })
      case options.changes(reported, option.values([wanted])) {
        [#(key, name), ..] ->
          request(
            agent,
            id,
            acp.set_option_method,
            acp.set_option(session, key, name),
            wire.SettingMode(main, value),
          )
        [] ->
          send(
            remember(agent, main, session),
            socket,
            jsonrpc.result(jsonrpc.NumberId(id), albedo_json.to_json(value)),
          )
      }
    }
  }
}

fn remember(agent: Agent, main: Bool, session: String) -> Agent {
  case main {
    True -> Agent(..agent, main: Some(session))
    False -> Agent(..agent, asides: list.take([session, ..agent.asides], 64))
  }
}

/// waiting on the socket here would block the reply we need
fn callback(
  owner: process.Pid,
  subject: Subject(Event),
  body: String,
) -> Result(String, Nil) {
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  process.send(subject, Mcp(body, reply))
  let result =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(3_660_000)
    |> result.unwrap(Error(Nil))
  process.demonitor_process(monitor)
  result
}
