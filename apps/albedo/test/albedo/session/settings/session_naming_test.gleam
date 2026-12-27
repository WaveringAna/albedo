//// Named regressions for session naming.
////
//// Defect: the first human message of a session that already has a name
//// marks its initial title attempt pending though it starts none, so a
//// reload after the name is cleared requests a title nobody started.
//// session_naming_model_test generates the general case.

import albedo/session
import albedo/support/turn_harness as h
import albedo_property
import gleam/erlang/process
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/otp/actor

fn select(
  session: session.Session,
  name: Option(String),
) -> Result(json.Json, String) {
  actor.call(session, 5000, session.ChangeName(name, _))
}

/// A session the person named before its first message never has an
/// initial title to retry: clearing the name and reloading starts none.
pub fn a_named_first_message_leaves_no_title_to_retry_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([h.text("answer")], [])
  let assert Ok(_) = select(harness.session, Some("Mine"))
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let assert Ok(_) = select(harness.session, None)
  // A title the reload wrongly resumes would still be waiting on this.
  let reached = process.new_subject()
  h.push_titles(harness, [h.Reply([], h.Waits(reached, h.text_turn("late")))])
  let harness = h.restart(harness)
  assert session.generate_title(harness.session) == Ok(Nil)
    as "a reload resumed an initial title that never ran"
  let assert Ok(release) = process.receive(reached, 20_000)
  process.send(release, Nil)
  h.stop(harness)
}
