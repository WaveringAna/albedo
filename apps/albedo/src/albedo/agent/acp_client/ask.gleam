//// One question put to an agent's conversation outside a turn's own work:
//// a prompt whose answer is only the text the agent writes. Nothing is
//// stored or shown, no python call is served, and what the agent asks
//// meanwhile is refused. It runs in the calling process, which may be a
//// turn's worker being stopped.

import albedo/agent/acp_client/connection.{type Connection}
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo/records/turn
import albedo_clock
import albedo_sdk/local_agent
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option}
import gleam/result

/// How long a part of a long prompt waits for the agent to take it.
const taken_wait_ms = 30_000

/// How long the agent may stay silent before the question is given up.
const silence_ms = 600_000

pub type Answer {
  Answer(text: String, stop: wire.StopReason, usage: Option(wire.Usage))
}

pub type Failure {
  /// The calling worker was stopped before the agent answered.
  Stopped
  /// The agent answered that it could not run the prompt. Its conversation
  /// stands as it was, so the question can be asked again.
  Refused(reason: String)
  Failed(reason: String)
}

type Message {
  Heard(connection.Event)
  Answered(Result(decode.Dynamic, connection.Failure))
  Stop
}

/// Sends `blocks` to `conversation` as a prompt and answers what the agent
/// wrote back. `text_bytes` is the most text the agent takes in one prompt,
/// when it has a limit: longer blocks go as several prompts
/// (`prompt.parts`), each after the first sent once the agent took the one
/// before, which it shows by answering that one.
pub fn ask(
  agent: Connection,
  conversation: String,
  blocks: List(wire.Block),
  text_bytes: Option(Int),
) -> Result(Answer, Failure) {
  let events = process.new_subject()
  connection.listen(agent, events)
  let send = fn(part) {
    connection.call(agent, wire.prompt_method, wire.prompt(conversation, part))
  }
  let reply = case prompt.parts(blocks, text_bytes) {
    [] -> send(blocks)
    [first, ..rest] ->
      list.fold(rest, send(first), fn(earlier, part) {
        let reply = send(part)
        let _taken = process.receive(earlier, taken_wait_ms)
        reply
      })
  }
  collect(agent, conversation, events, reply, "", deadline())
}

fn deadline() -> Int {
  albedo_clock.monotonic_ms() + silence_ms
}

fn collect(
  agent: Connection,
  conversation: String,
  events: Subject(connection.Event),
  reply: connection.Reply,
  text: String,
  silent_at: Int,
) -> Result(Answer, Failure) {
  let again = fn(text) {
    collect(agent, conversation, events, reply, text, deadline())
  }
  let received =
    process.new_selector()
    |> process.select_map(events, Heard)
    |> process.select_map(reply, Answered)
    |> turn.select_stop(Stop)
    |> process.selector_receive(int.max(
      0,
      silent_at - albedo_clock.monotonic_ms(),
    ))
  case received {
    Error(Nil) -> {
      cancel(agent, conversation)
      Error(Failed("the agent went silent"))
    }
    Ok(Stop) -> {
      cancel(agent, conversation)
      Error(Stopped)
    }
    Ok(Heard(local_agent.Notified(method, params))) ->
      case method == wire.update_method, decode.run(params, wire.update()) {
        True, Ok(#(about, wire.MessageChunk(more))) if about == conversation ->
          again(text <> more)
        _, _ -> again(text)
      }
    Ok(Heard(local_agent.Requested(id, method, _))) -> {
      case method == wire.permission_method {
        True -> connection.answer(agent, id, wire.cancelled())
        False ->
          connection.refuse(
            agent,
            id,
            -32_601,
            "albedo does not serve " <> method <> " here",
          )
      }
      again(text)
    }
    Ok(Heard(local_agent.Ended(why))) -> Error(Failed(why))
    Ok(Answered(outcome)) -> answered(outcome, text)
  }
}

fn answered(
  outcome: Result(decode.Dynamic, connection.Failure),
  text: String,
) -> Result(Answer, Failure) {
  case outcome |> result.map(decode.run(_, wire.stopped())) {
    Ok(Ok(wire.Stopped(stop, usage))) -> Ok(Answer(text, stop, usage))
    Ok(Error(_)) -> Error(Failed("the agent's answer could not be read"))
    Error(local_agent.Refused(_, message)) ->
      Error(Refused("the agent refused the prompt: " <> message))
    Error(local_agent.Gone(why)) -> Error(Failed(why))
    Error(local_agent.TimedOut) -> Error(Failed("the agent went silent"))
  }
}

fn cancel(agent: Connection, conversation: String) -> Nil {
  connection.notify(agent, wire.cancel_method, wire.cancel(conversation))
}
