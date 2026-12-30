import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_clock
import albedo_ext_proxy/relay_wire as wire
import albedo_json
import albedo_sdk/local_agent
import albedo_sdk/profiles
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}
import mist

pub fn flavor(profile: profiles.Provider) -> String {
  option.then(profile.agent, fn(agent) {
    profiles.agent_flavor_name(agent.flavor)
  })
  |> option.unwrap("generic")
}

pub fn serve(
  home: String,
  agents: local_agent.Agents,
  shared: fn(String) -> Bool,
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  mist.websocket(
    live,
    fn(state, event, socket) {
      case state, event {
        Waiting(subject), mist.Text(text) ->
          start(home, shared, agents, socket, subject, text)
        Running(running), _ -> handle(running, event, socket)
        Waiting(_), mist.Custom(Expired) ->
          refuse(socket, "no handshake arrived in 15 seconds")
        _, _ -> mist.stop()
      }
    },
    init,
    close,
  )
}

type State {
  Waiting(Subject(Event))
  Running(Agent)
}

type Event {
  Expired
  Lost
  Report(local_agent.Event)
  Reply(Int, wire.Effect, Result(Dynamic, local_agent.Failure))
  Mcp(String, Subject(String))
}

type Agent {
  Agent(
    agent: local_agent.Agent,
    name: String,
    /// False once the host stops sharing the profile.
    allowed: fn() -> Bool,
    base: process.Selector(Event),
    pending: Dict(Int, #(wire.Effect, local_agent.Reply)),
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
    Running(agent) -> agent.agent.stop()
  }
}

fn start(
  home: String,
  shared: fn(String) -> Bool,
  agents: local_agent.Agents,
  socket: mist.WebsocketConnection,
  subject: Subject(Event),
  text: String,
) -> mist.Next(State, Event) {
  let hello = {
    use name <- decode.field("profile", decode.string)
    use flavor <- decode.field("flavor", decode.string)
    use instructions <- decode.field("instructions", decode.string)
    decode.success(#(name, flavor, instructions))
  }
  let events = process.new_subject()
  let unshared = fn(name: String) { "profile " <> name <> " is not shared" }
  let opened = {
    use <- bool.guard(
      string.code_unit_size(text) > local_agent.line_cap_bytes,
      Error("the handshake is over 64 MiB"),
    )
    use #(name, wanted, instructions) <- result.try(
      json.parse(text, hello)
      |> result.replace_error("the handshake could not be read"),
    )
    use <- bool.guard(!shared(name), Error(unshared(name)))
    use profile <- result.try(
      profiles.named(home, name) |> result.replace_error(unshared(name)),
    )
    use <- bool.guard(
      profile.extension != "acp" || !profile.chat,
      Error(unshared(name)),
    )
    use <- bool.guard(
      flavor(profile) != wanted,
      Error("profile " <> name <> " runs no " <> wanted <> " agent"),
    )
    use agent <- result.try(
      agents.start(
        profile,
        instructions,
        callback(process.self(), subject, _),
        events,
      )
      |> result.map_error(fn(why) { "the agent could not start: " <> why }),
    )
    Ok(
      #(agent, name, fn() {
        shared(name) && profiles.named(home, name) == Ok(profile)
      }),
    )
  }
  case opened {
    Error(why) -> refuse(socket, why)
    Ok(#(agent, name, allowed)) -> {
      let base =
        process.new_selector()
        |> process.select(subject)
        |> process.select_map(events, Report)
        |> process.select_specific_monitor(process.monitor(agent.pid), fn(_) {
          Lost
        })
      next(Agent(agent, name, allowed, base, dict.new(), None, dict.new(), []))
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

fn refuse(
  socket: mist.WebsocketConnection,
  reason: String,
) -> mist.Next(State, Event) {
  let told =
    json.object([#("relay_error", json.string(scalars.take(reason, 4096)))])
    |> json.to_string
  let _sent = mist.send_text_frame(socket, told)
  mist.stop()
}

fn send(
  agent: Agent,
  socket: mist.WebsocketConnection,
  frame: StringTree,
) -> mist.Next(State, Event) {
  let text = string_tree.to_string(frame)
  case string.code_unit_size(text) > local_agent.line_cap_bytes {
    True -> refuse(socket, "a message to the editor is over 64 MiB")
    False ->
      case mist.send_text_frame(socket, text) {
        Ok(Nil) -> next(agent)
        Error(_) -> mist.stop()
      }
  }
}

fn frame(parts: List(#(String, Json))) -> StringTree {
  json.to_string_tree(json.object([#("jsonrpc", json.string("2.0")), ..parts]))
}

fn encoded(id: local_agent.Id) -> Json {
  case id {
    local_agent.NumberId(number) -> json.int(number)
    local_agent.TextId(text) -> json.string(text)
  }
}

fn sessions(agent: Agent) -> List(String) {
  list.append(option.values([agent.main]), agent.asides)
}

fn handle(
  agent: Agent,
  event: mist.WebsocketMessage(Event),
  socket: mist.WebsocketConnection,
) -> mist.Next(State, Event) {
  case event {
    mist.Text(text) -> read(agent, socket, text)
    mist.Custom(Report(shown)) -> forwarded(agent, socket, shown)
    mist.Custom(Reply(id, effect, answer)) ->
      replied(
        Agent(..agent, pending: dict.delete(agent.pending, id)),
        socket,
        id,
        effect,
        answer,
      )
    mist.Custom(Mcp(body, reply)) -> tool(agent, socket, body, reply)
    mist.Custom(Lost) -> refuse(socket, "the agent exited")
    mist.Custom(Expired) -> mist.continue(Running(agent))
    _ -> refuse(socket, "a frame the relay cannot read")
  }
}

fn forwarded(
  agent: Agent,
  socket: mist.WebsocketConnection,
  event: local_agent.Event,
) -> mist.Next(State, Event) {
  case event {
    local_agent.Notified(method, params) ->
      send(
        agent,
        socket,
        frame([
          #("method", json.string(method)),
          #("params", albedo_json.to_json(params)),
        ]),
      )
    local_agent.Requested(id, method, params) ->
      send(
        agent,
        socket,
        frame([
          #("id", encoded(id)),
          #("method", json.string(method)),
          #("params", albedo_json.to_json(params)),
        ]),
      )
    local_agent.Ended(reason) -> refuse(socket, "the agent ended: " <> reason)
  }
}

fn read(
  agent: Agent,
  socket: mist.WebsocketConnection,
  text: String,
) -> mist.Next(State, Event) {
  use <- bool.lazy_guard(
    string.code_unit_size(text) > local_agent.line_cap_bytes,
    fn() { refuse(socket, "a message from the editor is over 64 MiB") },
  )
  case json.parse(text, decode.dynamic) {
    Error(_) -> refuse(socket, "a message that is not JSON")
    Ok(value) -> requested(agent, socket, value)
  }
}

fn requested(
  agent: Agent,
  socket: mist.WebsocketConnection,
  value: Dynamic,
) -> mist.Next(State, Event) {
  case decode.run(value, wire.message(sessions(agent))) {
    Error(errors) -> refuse(socket, unreadable(errors))
    Ok(message) -> client(agent, socket, message)
  }
}

fn unreadable(errors: List(decode.DecodeError)) -> String {
  errors
  |> list.first
  |> result.map(fn(error) { error.expected })
  |> result.unwrap("a message the relay could not read")
}

fn tool(
  agent: Agent,
  socket: mist.WebsocketConnection,
  body: String,
  reply: Subject(String),
) -> mist.Next(State, Event) {
  use <- bool.lazy_guard(dict.size(agent.callbacks) >= 16, fn() {
    refuse(socket, "too many tool calls wait at once")
  })
  let id = ids.unique_int()
  send(
    Agent(..agent, callbacks: dict.insert(agent.callbacks, id, reply)),
    socket,
    json.object([#("mcp", json.int(id)), #("body", json.string(body))])
      |> json.to_string_tree,
  )
}

fn client(
  agent: Agent,
  socket: mist.WebsocketConnection,
  message: wire.Message,
) -> mist.Next(State, Event) {
  case message {
    wire.Callback(id, body) ->
      case dict.get(agent.callbacks, id) {
        Error(_) -> refuse(socket, "a tool call the relay no longer holds")
        Ok(reply) -> {
          process.send(reply, body)
          next(Agent(..agent, callbacks: dict.delete(agent.callbacks, id)))
        }
      }
    wire.Call(id, effect, params) -> {
      use <- bool.lazy_guard(dict.has_key(agent.pending, id), fn() {
        refuse(socket, "request " <> int.to_string(id) <> " was sent again")
      })
      use <- bool.lazy_guard(dict.size(agent.pending) >= 64, fn() {
        refuse(socket, "too many requests wait at once")
      })
      use <- bool.lazy_guard(
        case effect {
          wire.Prompt(..) | wire.Open(..) -> !agent.allowed()
          _ -> False
        },
        fn() {
          refuse(socket, "profile " <> agent.name <> " is no longer shared")
        },
      )
      case run(agent.agent, effect, params) {
        Error(Nil) -> refuse(socket, "a prompt block the agent cannot take")
        Ok(reply) ->
          next(
            Agent(
              ..agent,
              pending: dict.insert(agent.pending, id, #(effect, reply)),
            ),
          )
      }
    }
    wire.Cancel(session) -> {
      agent.agent.cancel(session)
      next(agent)
    }
    wire.Answer(id, choice) -> {
      agent.agent.answer(id, choice)
      next(agent)
    }
  }
}

fn run(
  agent: local_agent.Agent,
  effect: wire.Effect,
  params: Dynamic,
) -> Result(local_agent.Reply, Nil) {
  case effect {
    wire.Greeting -> Ok(agent.greet())
    wire.Open(python) -> Ok(agent.open(python, params))
    wire.Close(session) -> Ok(agent.close(session))
    wire.Prompt(session, steering) -> agent.prompt(session, steering, params)
    wire.Set(session, option, value) -> Ok(agent.set(session, option, value))
  }
}

fn replied(
  agent: Agent,
  socket: mist.WebsocketConnection,
  id: Int,
  effect: wire.Effect,
  answer: Result(Dynamic, local_agent.Failure),
) -> mist.Next(State, Event) {
  let id = json.int(id)
  case answer {
    Error(local_agent.Refused(code, message)) ->
      send(
        agent,
        socket,
        frame([
          #("id", id),
          #(
            "error",
            json.object([
              #("code", json.int(code)),
              #("message", json.string(message)),
            ]),
          ),
        ]),
      )
    Error(local_agent.Gone(reason)) ->
      refuse(socket, "the agent ended: " <> reason)
    Error(local_agent.TimedOut) ->
      refuse(socket, "the agent did not answer in time")
    Ok(value) ->
      case effect {
        wire.Greeting ->
          send(
            agent,
            socket,
            frame([#("id", id), #("result", wire.greeting(value))]),
          )
        wire.Open(python) ->
          case decode.run(value, decode.at(["sessionId"], decode.string)) {
            Error(_) -> refuse(socket, "the agent opened no conversation")
            Ok(session) ->
              send(
                remember(agent, python, session),
                socket,
                frame([#("id", id), #("result", albedo_json.to_json(value))]),
              )
          }
        wire.Close(session) ->
          send(
            closed(agent, session),
            socket,
            frame([#("id", id), #("result", albedo_json.to_json(value))]),
          )
        _ ->
          send(
            agent,
            socket,
            frame([#("id", id), #("result", albedo_json.to_json(value))]),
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

fn remember(agent: Agent, python: Bool, session: String) -> Agent {
  case python {
    True -> Agent(..agent, main: Some(session))
    False -> Agent(..agent, asides: list.take([session, ..agent.asides], 64))
  }
}

/// waiting on the socket here would block the reply we need
fn callback(
  owner: Pid,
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
