//// A parent's model switch for its child (`session_switch`, `agents`'
//// `child.switch(model)`; robot-docs/agent-sessions.md).
////
//// The contract: an idle session switches at once. A busy one keeps one
//// pending switch, which a newer one replaces and a refused one leaves
//// alone, and applies it at the next provider request, after the tool
//// round in flight, without stopping the turn. A pending switch is saved:
//// a restart applies it. A switch changes only the session, never the
//// profile's saved defaults. It may name one of the tiers its model offers,
//// which the same turn's next request goes out on; a switch to another model
//// that names none leaves the session on none.
////
//// Defects: a request sent on the old model after the switch applied, or
//// on the new one before the round in flight finished; two pending
//// switches both applied, or the older one winning; a refused switch that
//// clears or replaces the pending one; a pending switch lost by a restart;
//// a switch written into config.json; a tier that is saved but not sent, that
//// follows a session to a model it was not chosen for, or that is accepted
//// unoffered. The session runs on the in-process
//// harness with a scripted provider whose first reply waits for the test,
//// so the switches land while a tool round is in flight.

import albedo/history/conversation
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_file
import albedo_model as types
import albedo_property
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const caller = "the-parent"

fn catalog() -> h.Catalog {
  h.Catalog(
    [
      #("first", [types.Low, types.High]),
      #("second", [types.Medium, types.High]),
      #("third", [types.Low, types.Medium, types.High]),
      #(h.tierless, [types.Low]),
    ],
    None,
  )
}

fn model(harness: h.Harness) -> String {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  captured.configuration.model
}

fn defaults(harness: h.Harness) -> BitArray {
  let assert Ok(bytes) = albedo_file.read(harness.home <> "/config.json")
  bytes
}

/// The models of the requests that carried turns, oldest first.
fn models(harness: h.Harness) -> List(String) {
  h.requests(harness)
  |> list.filter(fn(request) { !h.is_title(request) })
  |> list.map(fn(request) { request.model })
}

/// A python call whose request waits for the test before it is answered.
fn held_call(reached: process.Subject(process.Subject(Nil))) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = h.python("call_1", "print(1)")
  h.Reply(events, h.Waits(reached, turn))
}

pub fn an_idle_session_switches_at_once_and_keeps_the_defaults_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([h.text("before")], [], catalog())
  let _ = h.say(harness, "first turn")
  h.idle(harness, 30_000)
  let saved = defaults(harness)
  assert session.switch_model(
      harness.session,
      caller,
      "scripted",
      "second",
      None,
    )
    == Ok(False)
  assert model(harness) == "second"
  h.push(harness, [h.text("after")])
  let _ = h.say(harness, "second turn")
  h.idle(harness, 30_000)
  assert models(harness) == ["first", "second"]
  assert defaults(harness) == saved
  h.stop(harness)
}

pub fn a_busy_session_applies_its_last_switch_after_the_round_in_flight_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog([held_call(reached), h.text("done")], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(release) = process.receive(reached, 20_000)
  // Queued, replaced by a newer one, and left alone by a refused one.
  assert session.switch_model(
      harness.session,
      caller,
      "scripted",
      "second",
      None,
    )
    == Ok(True)
  assert session.switch_model(
      harness.session,
      caller,
      "scripted",
      "third",
      None,
    )
    == Ok(True)
  let assert Error(_) =
    session.switch_model(
      harness.session,
      caller,
      "no-such-profile",
      "second",
      None,
    )
  assert model(harness) == "first"
  process.send(release, Nil)
  h.idle(harness, 30_000)
  // The held request went out on the old model; the one after its tool
  // round, in the same turn, on the last switch.
  assert models(harness) == ["first", "third"]
  assert model(harness) == "third"
  let notes =
    h.transcript(harness)
    |> list.map(h.describe)
    |> list.filter(fn(line) { string.contains(line, "model switched") })
  assert list.length(notes) == 1 as string.inspect(notes)
  h.stop(harness)
}

pub fn a_restart_applies_the_saved_pending_switch_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness = h.start_with_catalog([held_call(reached)], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(_release) = process.receive(reached, 20_000)
  assert session.switch_model(
      harness.session,
      caller,
      "scripted",
      "second",
      None,
    )
    == Ok(True)
  // The restarted session resumes the interrupted turn, on the switch.
  h.push(harness, [h.text("resumed")])
  let harness = h.restart(harness)
  h.idle(harness, 30_000)
  assert model(harness) == "second"
  let assert Ok(last) = list.last(models(harness))
  assert last == "second"
  assert conversation.pending_switch(runtime.ledger(harness.host), harness.id)
    == Ok(None)
  h.stop(harness)
}

pub fn a_refused_switch_changes_nothing_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([], [], catalog())
  let saved = defaults(harness)
  let assert Error(_) =
    session.switch_model(
      harness.session,
      caller,
      "no-such-profile",
      "second",
      None,
    )
  assert model(harness) == "first"
  assert defaults(harness) == saved
  assert conversation.pending_switch(runtime.ledger(harness.host), harness.id)
    == Ok(None)
  h.stop(harness)
}

fn tier(harness: h.Harness) -> option.Option(String) {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  captured.configuration.tier
}

fn switch(
  harness: h.Harness,
  model: String,
  tier: option.Option(String),
) -> Result(Bool, String) {
  session.switch_model(harness.session, caller, "scripted", model, tier)
}

pub fn a_tier_rides_the_next_request_and_stays_with_its_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog([held_call(reached), h.text("done")], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(release) = process.receive(reached, 20_000)
  assert switch(harness, "second", Some("fast")) == Ok(True)
  assert tier(harness) == None
  process.send(release, Nil)
  h.idle(harness, 30_000)
  assert h.tiers(harness) == [None, Some("fast")]
  assert #(model(harness), tier(harness)) == #("second", Some("fast"))
  // The same model keeps it, or changes it alone.
  assert switch(harness, "second", None) == Ok(False)
  assert tier(harness) == Some("fast")
  assert switch(harness, "second", Some("slow")) == Ok(False)
  assert tier(harness) == Some("slow")
  assert switch(harness, "second", Some("default")) == Ok(False)
  assert tier(harness) == None
  assert switch(harness, "second", Some("slow")) == Ok(False)
  assert switch(harness, "third", None) == Ok(False)
  assert tier(harness) == None
  h.stop(harness)
}

pub fn a_pending_tier_is_dropped_with_its_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog([held_call(reached), h.text("done")], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(release) = process.receive(reached, 20_000)
  assert switch(harness, "second", Some("fast")) == Ok(True)
  assert switch(harness, "third", None) == Ok(True)
  process.send(release, Nil)
  h.idle(harness, 30_000)
  assert h.tiers(harness) == [None, None]
  assert #(model(harness), tier(harness)) == #("third", None)
  h.stop(harness)
}

pub fn a_restart_applies_a_saved_pending_tier_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness = h.start_with_catalog([held_call(reached)], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(_release) = process.receive(reached, 20_000)
  assert switch(harness, "first", Some("slow")) == Ok(True)
  h.push(harness, [h.text("resumed")])
  let harness = h.restart(harness)
  h.idle(harness, 30_000)
  assert list.last(h.tiers(harness)) == Ok(Some("slow"))
  assert tier(harness) == Some("slow")
  h.stop(harness)
}

pub fn an_unoffered_tier_is_refused_and_leaves_the_pending_switch_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog([held_call(reached), h.text("done")], [], catalog())
  let _ = h.say(harness, "work")
  let assert Ok(release) = process.receive(reached, 20_000)
  assert switch(harness, "second", Some("slow")) == Ok(True)
  let assert Error(unknown) = switch(harness, "third", Some("warp"))
  assert string.contains(unknown, "warp")
    && string.contains(unknown, "fast, slow")
  let assert Error(untiered) = switch(harness, h.tierless, Some("fast"))
  assert string.contains(untiered, "this model has one tier")
  process.send(release, Nil)
  h.idle(harness, 30_000)
  assert #(model(harness), tier(harness)) == #("second", Some("slow"))
  h.stop(harness)
}
