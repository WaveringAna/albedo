//// One agent program and the JSON-RPC conversation with it over its stdio.
//// A process of its own holds the port, so the agent outlives any one turn:
//// it ends when its owner exits, when it is closed, or when the agent does.

import albedo/agent/acp_client/jsonrpc
import albedo_ports
import albedo_ports/subprocess
import albedo_process
import albedo_sdk/extension
import albedo_sdk/helper
import albedo_sdk/local_agent
import albedo_sdk/profiles
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/json.{type Json}
import gleam/list
import gleam/option
import gleam/result
import gleam/string_tree.{type StringTree}

/// The longest chunk the port hands over at once; a longer line arrives in
/// several chunks.
const chunk_bytes = 1_048_576

const start_wait_ms = 10_000

/// How to run an agent. `environment` is added to the variables a command
/// line tool inherits (`subprocess.command_environment`).
pub type Launch {
  Launch(
    executable: String,
    arguments: List(String),
    environment: List(#(String, String)),
    cwd: String,
  )
  /// An agent an extension's helper connects to. The helper reads its
  /// setup from the first line of its stdin.
  Helper(
    agent: extension.AgentProxy,
    flavor: profiles.AgentFlavor,
    instructions: String,
    cwd: String,
  )
}

/// What the agent sent that answers no request. `params` is untrusted.
pub type Event {
  Notified(method: String, params: Dynamic)
  /// A request the agent waits on: `answer` or `refuse` it by `id`.
  Requested(id: jsonrpc.Id, method: String, params: Dynamic)
  /// The agent is gone. Nothing follows, and every waiting call has failed.
  Ended(reason: String)
}

pub type Failure {
  Refused(jsonrpc.Rejection)
  Gone(reason: String)
  TimedOut
}

pub opaque type Connection {
  Connection(subject: Subject(Message), pid: Pid)
}

/// A reply that arrives on its own subject, so a caller can wait for it
/// while it also reads events.
pub type Reply =
  Subject(Result(Dynamic, Failure))

type Message {
  Call(
    method: String,
    params: Json,
    answer: fn(Result(Dynamic, Failure)) -> Nil,
  )
  Notify(method: String, params: Json)
  Answer(frame: StringTree)
  Listen(events: Subject(Event))
  Quiet(told: Subject(Nil))
  Close
  OwnerDown
  FromPort(albedo_ports.Event)
  Stray
}

type State {
  State(
    subject: Subject(Message),
    port: Port,
    helped: Bool,
    owner: Monitor,
    report: fn(Event) -> Nil,
    next_id: Int,
    pending: Dict(Int, fn(Result(Dynamic, Failure)) -> Nil),
    /// Who waits for `pending` to empty (`quiet`).
    waiting: List(Subject(Nil)),
    line: BytesTree,
    line_bytes: Int,
  )
}

/// Starts the agent. It ends when `owner` exits. `events` receives what the
/// agent sends until `listen` names another subject.
pub fn start(
  launch: Launch,
  owner: Pid,
  events: Subject(Event),
) -> Result(Connection, String) {
  start_reported(launch, owner, fn(event) { process.send(events, event) })
}

/// Starts the agent. It ends when `owner` exits. `report` receives what the
/// agent sends until `listen` names another subject.
pub fn start_reported(
  launch: Launch,
  owner: Pid,
  report: fn(Event) -> Nil,
) -> Result(Connection, String) {
  let started = process.new_subject()
  let pid = process.spawn_unlinked(fn() { run(launch, owner, report, started) })
  case process.receive(started, start_wait_ms) {
    Ok(Ok(subject)) -> Ok(Connection(subject, pid))
    Ok(Error(reason)) -> Error(reason)
    Error(Nil) -> {
      albedo_process.unlink_and_kill(pid)
      Error("the agent did not start in time")
    }
  }
}

/// Sends a request. Its answer arrives on the returned subject, which the
/// calling process owns.
pub fn call(connection: Connection, method: String, params: Json) -> Reply {
  let reply = process.new_subject()
  call_answered(connection, method, params, process.send(reply, _))
  reply
}

/// Sends a request, handing its answer to `answer` when it arrives.
pub fn call_answered(
  connection: Connection,
  method: String,
  params: Json,
  answer: fn(Result(Dynamic, Failure)) -> Nil,
) -> Nil {
  process.send(connection.subject, Call(method, params, answer))
}

/// Waits `timeout_ms` for `reply`. A connection that ends first answers
/// `Gone`, so `TimedOut` means the agent is still there and silent.
pub fn await(reply: Reply, timeout_ms: Int) -> Result(Dynamic, Failure) {
  case process.receive(reply, timeout_ms) {
    Ok(outcome) -> outcome
    Error(Nil) -> Error(TimedOut)
  }
}

pub fn notify(connection: Connection, method: String, params: Json) -> Nil {
  process.send(connection.subject, Notify(method, params))
}

/// Answers a request the agent sent.
pub fn answer(connection: Connection, id: jsonrpc.Id, result: Json) -> Nil {
  process.send(connection.subject, Answer(jsonrpc.result(id, result)))
}

/// Answers a request the agent sent with an error.
pub fn refuse(
  connection: Connection,
  id: jsonrpc.Id,
  code: Int,
  message: String,
) -> Nil {
  process.send(connection.subject, Answer(jsonrpc.error(id, code, message)))
}

/// Sends what the agent sends from now on to `events`.
pub fn listen(connection: Connection, events: Subject(Event)) -> Nil {
  process.send(connection.subject, Listen(events))
}

/// Tells the returned subject once the agent has answered every request
/// sent before this call. An agent reports on a prompt before it answers
/// it, and events are passed on in the order they arrive, so by then
/// nothing an earlier prompt reported is still on its way. A connection
/// that ends first tells nothing.
pub fn quiet(connection: Connection) -> Subject(Nil) {
  let told = process.new_subject()
  process.send(connection.subject, Quiet(told))
  told
}

/// Ends the agent. Callers that need it gone monitor `pid`.
pub fn close(connection: Connection) -> Nil {
  process.send(connection.subject, Close)
}

pub fn pid(connection: Connection) -> Pid {
  connection.pid
}

fn run(
  launch: Launch,
  owner: Pid,
  report: fn(Event) -> Nil,
  started: Subject(Result(Subject(Message), String)),
) -> Nil {
  let owner_monitor = process.monitor(owner)
  let opened = case launch {
    Launch(executable, arguments, extra, cwd) ->
      local(executable, arguments, extra, cwd)
    Helper(agent, flavor, instructions, _) ->
      helped(agent, flavor, instructions)
  }
  case opened, process.is_alive(owner) {
    Error(reason), _ -> process.send(started, Error(reason))
    Ok(port), False -> {
      albedo_ports.kill(port)
      process.send(started, Error("the agent's owner exited"))
    }
    Ok(port), True -> {
      let subject = process.new_subject()
      process.send(started, Ok(subject))
      loop(State(
        subject:,
        port:,
        helped: case launch {
          Helper(..) -> True
          _ -> False
        },
        owner: owner_monitor,
        report: report,
        next_id: 1,
        pending: dict.new(),
        waiting: [],
        line: bytes_tree.new(),
        line_bytes: 0,
      ))
    }
  }
}

fn local(
  executable: String,
  arguments: List(String),
  extra: List(#(String, String)),
  cwd: String,
) -> Result(Port, String) {
  albedo_ports.start(executable, [
    albedo_ports.Args(arguments),
    albedo_ports.Cd(cwd),
    albedo_ports.Env(environment(extra)),
    albedo_ports.Line(chunk_bytes),
    albedo_ports.Binary,
    albedo_ports.UseStdio,
    albedo_ports.ExitStatus,
    albedo_ports.Hide,
  ])
}

/// The daemon's entries come last, so a helper's own cannot replace them.
fn helped(
  agent: extension.AgentProxy,
  flavor: profiles.AgentFlavor,
  instructions: String,
) -> Result(Port, String) {
  use port <- result.try(
    helper.open(agent.helper, "agent-helper", [], [
      albedo_ports.Line(chunk_bytes),
    ]),
  )
  let setup =
    list.append(dict.to_list(agent.settings), [
      #(
        "flavor",
        json.string(option.unwrap(profiles.agent_flavor_name(flavor), "generic")),
      ),
      #("instructions", json.string(instructions)),
      #("profile", json.string(agent.profile)),
    ])
    |> json.object
    |> json.to_string_tree
    |> string_tree.append("\n")
    |> bytes_tree.from_string_tree
  case albedo_ports.send(port, setup) {
    Ok(Nil) -> Ok(port)
    Error(_) -> {
      albedo_ports.kill(port)
      Error("could not start the agent's helper")
    }
  }
}

fn environment(extra: List(#(String, String))) -> subprocess.PortEnvironment {
  let names = list.map(extra, fn(entry) { charlist.from_string(entry.0) })
  list.append(
    subprocess.command_environment(),
    subprocess.exact_environment(extra, [])
      |> list.filter(fn(entry) { list.contains(names, entry.0) }),
  )
}

fn loop(state: State) -> Nil {
  let selector =
    process.new_selector()
    |> process.select(state.subject)
    |> process.select_specific_monitor(state.owner, fn(_) { OwnerDown })
    |> albedo_ports.select(state.port, FromPort)
    |> process.select_other(fn(_) { Stray })
  case process.selector_receive_forever(selector) {
    Close -> stop(state, "the agent was closed")
    OwnerDown -> stop(state, "the agent's owner exited")
    Stray -> loop(state)
    Listen(events) ->
      loop(State(..state, report: fn(event) { process.send(events, event) }))
    Quiet(told) ->
      loop(settled(State(..state, waiting: [told, ..state.waiting])))
    Call(method, params, answer) -> {
      let id = state.next_id
      let state =
        State(
          ..state,
          next_id: id + 1,
          pending: dict.insert(state.pending, id, answer),
        )
      write(state, jsonrpc.request(id, method, params))
    }
    Notify(method, params) -> write(state, jsonrpc.notification(method, params))
    Answer(frame) -> write(state, frame)
    FromPort(event) -> from_port(state, event)
  }
}

fn from_port(state: State, event: albedo_ports.Event) -> Nil {
  case event {
    albedo_ports.LineData(bytes, complete) -> chunk(state, bytes, complete)
    albedo_ports.Exited(status) if state.helped ->
      stop(
        state,
        "the remote agent disconnected: " <> albedo_ports.describe_exit(status),
      )
    albedo_ports.Exited(status) ->
      stop(state, "the agent exited: " <> albedo_ports.describe_exit(status))
    _ -> loop(state)
  }
}

fn write(state: State, frame: StringTree) -> Nil {
  let line = bytes_tree.from_string_tree(string_tree.append(frame, "\n"))
  case albedo_ports.send(state.port, line) {
    Ok(Nil) -> loop(state)
    Error(reason) -> stop(state, "the agent stopped reading: " <> reason)
  }
}

fn chunk(state: State, bytes: BitArray, complete: Bool) -> Nil {
  let size = state.line_bytes + bit_array.byte_size(bytes)
  let line = bytes_tree.append(state.line, bytes)
  case complete, size > local_agent.line_cap_bytes {
    _, True -> stop(state, "the agent sent a line over 64 MiB")
    False, False -> loop(State(..state, line:, line_bytes: size))
    True, False ->
      received(
        State(..state, line: bytes_tree.new(), line_bytes: 0),
        bytes_tree.to_bit_array(line),
      )
  }
}

/// A line that is not a JSON-RPC message is skipped: an agent may log to its
/// stdout, and one stray line must not end a conversation. A helper's one
/// exception is a `relay_error` line, which says why it ended.
fn received(state: State, line: BitArray) -> Nil {
  case bit_array.to_string(line) |> result.try(jsonrpc.decode) {
    Error(Nil) ->
      case state.helped, relay_error(line) {
        True, Ok(reason) ->
          stop(state, "the remote agent disconnected: " <> reason)
        _, _ -> loop(state)
      }
    Ok(jsonrpc.Notification(method, params)) -> {
      state.report(Notified(method, params))
      loop(state)
    }
    Ok(jsonrpc.Request(id, method, params)) -> {
      state.report(Requested(id, method, params))
      loop(state)
    }
    Ok(jsonrpc.Response(id, outcome)) ->
      case dict.get(state.pending, id) {
        Error(Nil) -> loop(state)
        Ok(answer) -> {
          answer(case outcome {
            Ok(value) -> Ok(value)
            Error(rejection) -> Error(Refused(rejection))
          })
          loop(settled(State(..state, pending: dict.delete(state.pending, id))))
        }
      }
  }
}

fn relay_error(line: BitArray) -> Result(String, Nil) {
  bit_array.to_string(line)
  |> result.try(fn(text) {
    json.parse(text, decode.at(["relay_error"], decode.string))
    |> result.replace_error(Nil)
  })
}

/// `state` after telling whoever waits for quiet, when no request waits for
/// its answer.
fn settled(state: State) -> State {
  use <- bool.guard(!dict.is_empty(state.pending), state)
  list.each(state.waiting, process.send(_, Nil))
  State(..state, waiting: [])
}

fn stop(state: State, reason: String) -> Nil {
  albedo_ports.kill(state.port)
  dict.each(state.pending, fn(_id, answer) { answer(Error(Gone(reason))) })
  state.report(Ended(reason))
}
