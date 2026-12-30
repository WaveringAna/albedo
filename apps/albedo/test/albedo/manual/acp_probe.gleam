//// Live: one prompt through a real ACP agent, printing what it reports.
//// gleam run -m albedo/manual/acp_probe
////
//// Spends the signed-in account's quota. It checks what the unit tests
//// cannot: that the agent starts and signs in under the environment the
//// connection gives it, and that its live messages decode.

import albedo/agent/acp_client/connection.{type Connection, type Event}
import albedo/agent/acp_client/wire
import albedo_ports
import albedo_sdk/local_agent
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/string

pub fn main() -> Nil {
  let assert Ok(executable) = albedo_ports.find_executable("agy")
  let arguments = ["acp"]
  let events = process.new_subject()
  let assert Ok(agent) =
    connection.start(
      connection.Launch(executable, arguments, [], "/tmp"),
      process.self(),
      events,
    )
  let assert Ok(initialized) =
    connection.call(agent, wire.initialize_method, wire.initialize("probe"))
    |> connection.await(30_000)
  let assert Ok(about) = decode.run(initialized, wire.agent())
  io.println("agent: " <> string.inspect(about))
  let assert Ok(opened) =
    connection.call(
      agent,
      wire.new_session_method,
      wire.new_session("/tmp", [], None),
    )
    |> connection.await(60_000)
  let assert Ok(wire.Opened(session, options)) =
    decode.run(opened, wire.opened())
  io.println("session: " <> session <> " options: " <> string.inspect(options))
  let stopped =
    connection.call(
      agent,
      wire.prompt_method,
      wire.prompt(session, [wire.Text("Reply with exactly: hello from agy")]),
    )
  watch(agent, events, stopped)
  connection.close(agent)
}

fn watch(
  agent: Connection,
  events: Subject(Event),
  stopped: connection.Reply,
) -> Nil {
  let selector =
    process.new_selector()
    |> process.select_map(events, Ok)
    |> process.select_map(stopped, Error)
  case process.selector_receive(selector, 120_000) {
    Error(Nil) -> io.println("no word from the agent for two minutes")
    Ok(Error(outcome)) ->
      io.println("stopped: " <> string.inspect(result_of(outcome)))
    Ok(Ok(local_agent.Notified(method, params))) -> {
      io.println(
        method <> ": " <> string.inspect(decode.run(params, wire.update())),
      )
      watch(agent, events, stopped)
    }
    Ok(Ok(local_agent.Requested(id, method, _))) -> {
      io.println("refusing agent request " <> method)
      connection.refuse(agent, id, -32_601, "not supported by this probe")
      watch(agent, events, stopped)
    }
    Ok(Ok(local_agent.Ended(reason))) -> io.println("ended: " <> reason)
  }
}

fn result_of(outcome: Result(decode.Dynamic, connection.Failure)) -> String {
  case outcome {
    Ok(value) ->
      case decode.run(value, wire.stopped()) {
        Ok(wire.Stopped(reason, usage)) ->
          string.inspect(reason) <> " " <> string.inspect(usage)
        Error(errors) -> "undecodable: " <> int.to_string(list.length(errors))
      }
    Error(failure) -> "failed: " <> string.inspect(failure)
  }
}
