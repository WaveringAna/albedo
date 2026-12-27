//// Session stream replay (`session.read`, `http_session_stream.read_batch`)
//// against docs/http-streams.md "Session watch": a cursor of the current
//// actor's generation inside its replay window gets exactly the later
//// events, in order, and nothing more; a cursor from a replaced actor, or
//// one the window has evicted, gets a reset onto durable history; and a
//// reset that cannot read the transcript fails without handing out a
//// cursor.
////
//// The buffer's own window is checked in event_buffer_test. These run a
//// real session actor in process (`turn_harness`) so the actor's choice
//// between replay and reset is what is checked, without the inspection
//// probe and daemon restarts the end-to-end tests needed.

import albedo/http/sessions/http_session_stream
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_sdk/store
import albedo_sqlite
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn turn(harness: h.Harness, text: String) -> Nil {
  h.push(harness, [h.text("answer to " <> text)])
  let _ = h.say(harness, text)
  h.idle(harness, 10_000)
}

fn cursor(harness: h.Harness) -> session.Cursor {
  let assert Ok(Some(page)) = session.read(harness.session, None)
  page.cursor
}

fn texts(page: session.Page) -> String {
  page.events |> list.map(json.to_string) |> string.join("\n")
}

pub fn a_current_cursor_replays_only_later_events_in_order_test() -> Nil {
  let harness = h.start([], [])
  turn(harness, "already consumed")
  let old = cursor(harness)
  turn(harness, "next prompt")
  turn(harness, "last prompt")
  let assert Ok(Some(page)) = session.read(harness.session, Some(old))
  assert page.snapshot == None
  assert page.cursor.generation == old.generation
  assert page.cursor.sequence > old.sequence
  let replayed = texts(page)
  assert !string.contains(replayed, "already consumed")
  let assert Ok(#(_, after_next)) = string.split_once(replayed, "next prompt")
  assert string.contains(after_next, "last prompt")
  // Caught up: nothing more, and the cursor stays.
  let assert Ok(Some(caught_up)) =
    session.read(harness.session, Some(page.cursor))
  assert caught_up.events == []
  assert caught_up.snapshot == None
  assert caught_up.cursor == page.cursor
  h.stop(harness)
}

pub fn a_replaced_actors_cursor_resets_onto_durable_history_test() -> Nil {
  let harness = h.start([], [])
  turn(harness, "before the actor dies")
  let old = cursor(harness)
  // The actor is killed, as a crash would, not closed.
  let assert Ok(pid) = process.subject_owner(harness.session)
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  let harness = h.reopen(harness)
  turn(harness, "after the replacement")
  let assert Ok(Some(page)) = session.read(harness.session, Some(old))
  let assert Some(_) = page.snapshot
  assert page.cursor.generation != old.generation
  assert page.cursor == cursor(harness)
  h.stop(harness)
}

pub fn an_evicted_cursor_resets_in_the_same_generation_test() -> Nil {
  let harness = h.start([], [])
  turn(harness, "oldest prompt")
  let old = cursor(harness)
  // Alternating thinking and text never merge, so 300 events evict the
  // count-limited window. They are numbered because a reply that repeats
  // itself is cut off.
  let events =
    list.repeat(Nil, 150)
    |> list.index_map(fn(_, index) {
      let number = int.to_string(index) <> " "
      [
        types.ThinkingDelta("thought " <> number),
        types.TextDelta(0, 0, "answer " <> number),
      ]
    })
    |> list.flatten
  h.push(harness, [h.Reply(events, h.Ends(h.text_turn("done")))])
  let _ = h.say(harness, "newest prompt")
  h.idle(harness, 10_000)
  let assert Ok(Some(page)) = session.read(harness.session, Some(old))
  let assert Some(_) = page.snapshot
  assert page.cursor.generation == old.generation
  h.stop(harness)
}

pub fn a_reset_that_cannot_read_history_hands_out_no_cursor_test() -> Nil {
  let harness = h.start([], [])
  turn(harness, "committed history")
  let ledger = runtime.ledger(harness.host)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "ALTER TABLE transcript RENAME TO unavailable_transcript",
        on: db,
      )
    })
  let stale = session.Cursor("AAAAAAAAAAAAAAAAAAAAAA", 1)
  let assert Error(failure) =
    http_session_stream.read_batch(
      "secret",
      harness.host,
      harness.session,
      Some(stale),
      2,
    )
  assert failure.status == 503
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "ALTER TABLE unavailable_transcript RENAME TO transcript",
        on: db,
      )
    })
  h.stop(harness)
}

pub fn a_stopped_session_returns_no_next_batch_test() -> Nil {
  let harness = h.start([], [])
  let old = cursor(harness)
  let assert Ok(pid) = process.subject_owner(harness.session)
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  assert http_session_stream.read_batch(
      "secret",
      harness.host,
      harness.session,
      Some(old),
      2,
    )
    == Ok(None)
  h.stop(harness)
}
