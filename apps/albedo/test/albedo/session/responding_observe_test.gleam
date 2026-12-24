//// What a session's extensions hear of a turn's model answering. Defects: a
//// session that never tells its extensions the model responds, tells them
//// before the turn starts or after it ends, or tells them for a turn whose
//// only request failed before it answered.

import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_sdk/extension
import gleam/erlang/process.{type Subject}
import gleam/list

fn listener(heard: Subject(String)) -> extension.Extension {
  extension.Extension(
    "responding-listener",
    "reports turn events to the test",
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(..extension.empty(), observe: fn(_, event) {
            case event {
              extension.TurnStarted(_) -> process.send(heard, "started")
              extension.Responding -> process.send(heard, "responding")
              extension.TurnFailed(reason) ->
                process.send(heard, "failed:" <> reason)
              extension.TurnEnded(_) -> process.send(heard, "ended")
              _ -> Nil
            }
          }),
        )
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn turn(reply: h.Reply) -> List(String) {
  let heard = process.new_subject()
  let harness = h.start([reply], [listener(heard)])
  let _ = h.say(harness, "hello")
  h.idle(harness, 60_000)
  let events =
    list.map([0, 1], fn(_) {
      let assert Ok(event) = process.receive(heard, 10_000)
      event
    })
  let events = drain(heard, list.reverse(events))
  h.stop(harness)
  events
}

fn drain(heard: Subject(String), events: List(String)) -> List(String) {
  case process.receive(heard, 200) {
    Ok(event) -> drain(heard, [event, ..events])
    Error(Nil) -> list.reverse(events)
  }
}

pub fn extensions_hear_the_model_respond_within_its_turn_test() -> Nil {
  assert turn(h.text("an answer")) == ["started", "responding", "ended"]
}

pub fn a_turn_that_fails_before_answering_never_responds_test() -> Nil {
  let failed = h.Reply([], h.Fails(types.InvalidRequest("refused")))
  assert turn(failed) == ["started", "failed:invalid request: refused", "ended"]
}

pub fn a_cancelled_turn_never_reports_failure_test() -> Nil {
  let reached = process.new_subject()
  let heard = process.new_subject()
  let harness = h.start([h.Reply([], h.Hangs(reached))], [listener(heard)])
  let _ = h.say(harness, "hello")
  let assert Ok(Nil) = process.receive(reached, 20_000)
  assert session.interrupt(harness.session)
  h.idle(harness, 20_000)
  let events =
    list.map([0, 1], fn(_) {
      let assert Ok(event) = process.receive(heard, 10_000)
      event
    })
  let events = drain(heard, list.reverse(events))
  h.stop(harness)
  assert events == ["started", "ended"]
}
