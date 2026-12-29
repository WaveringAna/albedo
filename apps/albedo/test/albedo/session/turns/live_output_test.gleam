//// What a session publishes of a streaming reply under each live output mode
//// (`session_state.emit`): under `off` watchers see no text or thinking, yet
//// the active output, which crash salvage and commits read, holds all of it;
//// a session's own choice beats the home's default. A retry is paced afresh,
//// and a frame timer that fired after it was replaced publishes nothing.

import albedo/kernel/commands/tool_progress
import albedo/observation/active_output
import albedo/observation/event_buffer
import albedo/observation/events as view
import albedo/platform/bus/bus
import albedo/platform/settings/live_output
import albedo/records/history/conversation
import albedo/runtime
import albedo/session/session_state
import albedo/session/turns/session_progress
import albedo/support/scratch
import albedo/support/session_state_fixture
import albedo_clock
import albedo_model as types
import albedo_sdk/session_info
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn with_state(
  chosen: Option(live_output.Mode),
  default: live_output.Mode,
  check: fn(session_state.State(Nil)) -> Nil,
) -> Nil {
  let home = scratch.directory("albedo-live-output-")
  live_output.saved_default(home, default)
  let assert Ok(host) = runtime.start_with_extensions(home <> "/fixture.db", [])
  let assert Ok(_) = conversation.initialise(runtime.ledger(host))
  let info =
    session_info.Info(
      "live",
      "fixture",
      home,
      "model",
      "profile",
      types.ChatCompletions,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let state = session_state_fixture.state(home, host, info)
  check(session_state.State(..state, live_output: chosen))
  runtime.stop(host)
  scratch.cleanup(home)
}

/// Five thinking deltas and ten text deltas of one reply, each block under
/// its own id as providers name them, then the flush a commit starts with.
fn stream(state: session_state.State(Nil)) -> session_state.State(Nil) {
  let state =
    list.repeat("thought ", 5)
    |> list.fold(state, fn(state, text) {
      session_state.emit(state, view.Thinking("run", "m:thinking", text, None))
    })
  list.repeat("word ", 10)
  |> list.fold(state, fn(state, text) {
    session_state.emit(state, view.Text("run", "m:0:0", text))
  })
  |> session_state.flush_output
}

/// The text and thinking the stream carried, each joined.
fn published(state: session_state.State(Nil)) -> #(String, String) {
  let assert Ok(events) = event_buffer.since(state.events, 0, state.sequence)
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use text <- decode.optional_field(
      "data",
      "",
      decode.optional_field("text", "", decode.string, decode.success),
    )
    decode.success(#(kind, text))
  }
  list.fold(events, #("", ""), fn(acc, event) {
    case json.parse(json.to_string(event), decoder) {
      Ok(#("text", text)) -> #(acc.0 <> text, acc.1)
      Ok(#("thinking", text)) -> #(acc.0, acc.1 <> text)
      _ -> acc
    }
  })
}

fn kept(state: session_state.State(Nil)) -> List(String) {
  let assert Ok(segments) = active_output.contents(state.active_output)
  list.map(segments, fn(segment) { segment.1 })
}

/// Advance through the frame without waiting for its timer.
fn frame(
  state: session_state.State(Nil),
  event: view.Event,
) -> session_state.State(Nil) {
  let state = session_state.emit(state, event)
  let _ = option.map(state.output_timer, process.cancel_timer)
  session_state.publish_due(state)
}

fn activity(watch: bus.Subscription) -> List(#(Int, Int, String)) {
  let decoder = {
    use id <- decode.field("session_id", decode.string)
    use seq <- decode.subfield(["cursor", "sequence"], decode.int)
    use count <- decode.subfield(["activity", "output_scalars"], decode.int)
    use phase <- decode.subfield(["status", "phase"], decode.string)
    decode.success(#(id, seq, count, phase))
  }
  let assert bus.Batch(events, _) = bus.drain(watch)
  list.filter_map(events, fn(event) {
    case json.parse(event, decode.field("data", decoder, decode.success)) {
      Ok(#("live", seq, count, phase)) -> Ok(#(seq, count, phase))
      _ -> Error(Nil)
    }
  })
}

pub fn collection_coalesces_output_without_skipping_session_events_test() -> Nil {
  use state <- with_state(Some(live_output.Stream), live_output.Stream)
  let state =
    session_state.announce(session_state.State(..state, start_pending: True))
  let watch =
    bus.subscribe_filtered(process.self(), fn() { Nil }, [state.info.id])
  let think = fn(text) { view.Thinking("run", "thought", text, None) }
  let text = fn(word) { view.Text("run", "answer", word) }
  let state =
    state |> frame(think("a")) |> frame(think("b")) |> frame(think("c"))
  assert activity(watch) == [#(2, 1, "preparing")]
  let assert Some(window) = state.activity_window
  process.cancel_timer(window.timer)
  let state = session_state.activity_due(state)
  assert activity(watch) == [#(4, 3, "preparing")]

  let state = state |> frame(think("d")) |> frame(text("e")) |> frame(text("f"))
  assert activity(watch) == [#(5, 4, "preparing"), #(6, 5, "preparing")]
  let state =
    session_state.announce(session_state.State(..state, start_pending: False))
  assert activity(watch) == [#(7, 6, "preparing"), #(8, 6, "idle")]
  let state = session_state.activity_due(state)
  assert activity(watch) == []
  bus.unsubscribe(watch)
  assert published(state) == #("ef", "abcd")
}

pub fn unchanged_collection_rows_still_advance_replay_test() -> Nil {
  use state <- with_state(None, live_output.Stream)
  let watch =
    bus.subscribe_filtered(process.self(), fn() { Nil }, [state.info.id])
  // Restore the fixture's earlier timestamp so even events within one
  // millisecond exercise a change to observed_at.
  let announced = session_state.announce(state)
  let state =
    session_state.State(..announced, live_activity: state.live_activity)
    |> session_state.emit(view.Usage(None, None))
    |> session_state.emit(view.Committed(1, [], False))
    |> session_state.emit(view.Note("agent", "working"))
    |> session_state.emit(view.Note("agent", "working"))
  assert activity(watch) == [#(1, 0, "idle"), #(4, 0, "idle")]

  let call =
    tool_progress.running(
      state.tool_progress,
      generation: state.generation,
      run_id: "run",
      step: 1,
      attempt: 1,
      output_index: 0,
      tool_call_id: "call",
      name: "python",
    )
  let state =
    session_state.State(..state, tool_progress: call.projection)
    |> session_state.emit(view.ToolProgress(call.snapshot))
    |> session_state.emit(view.Usage(None, None))
    |> session_progress.clear_tool_progress
  assert activity(watch) == [#(6, 0, "idle"), #(8, 0, "idle")]
  bus.unsubscribe(watch)
  let assert Ok(events) = event_buffer.since(state.events, 0, state.sequence)
  assert list.length(events) == 8
}

pub fn off_publishes_nothing_and_keeps_the_whole_reply_test() -> Nil {
  use state <- with_state(Some(live_output.Off), live_output.Stream)
  let state = stream(state)
  assert published(state) == #("", "")
  assert kept(state)
    == [string.repeat("thought ", 5), string.repeat("word ", 10)]
}

pub fn stream_publishes_the_whole_reply_test() -> Nil {
  use state <- with_state(Some(live_output.Stream), live_output.Off)
  let state = stream(state)
  assert published(state)
    == #(string.repeat("word ", 10), string.repeat("thought ", 5))
  assert kept(state)
    == [string.repeat("thought ", 5), string.repeat("word ", 10)]
}

pub fn a_session_without_a_choice_follows_the_default_test() -> Nil {
  use state <- with_state(None, live_output.Off)
  assert published(stream(state)) == #("", "")
}

/// A status change still reaches watchers of a reply that is not published.
pub fn off_keeps_publishing_other_events_test() -> Nil {
  use state <- with_state(Some(live_output.Off), live_output.Stream)
  let before = state.sequence
  let state =
    session_state.emit(state, view.Text("run", "m", "word"))
    |> session_state.emit(view.Note("origin", "a note"))
  assert state.sequence > before
}

/// An attempt that failed while its block was unpublished leaves the retry
/// to stream under the session's choice now, though it reuses the ids.
pub fn a_retried_reply_is_paced_afresh_test() -> Nil {
  use state <- with_state(Some(live_output.Off), live_output.Off)
  let state = session_state.emit(state, view.Text("run", "m:0:0", "lost "))
  let state =
    session_state.State(..state, live_output: Some(live_output.Stream))
    |> session_progress.publish_active(view.Retry("run", 2, "overloaded", 0))
  let state =
    ["again ", "again "]
    |> list.fold(state, fn(state, text) {
      session_state.emit(state, view.Text("run", "m:0:0", text))
    })
    |> session_state.flush_output
  assert published(state) == #("again again ", "")
}

/// A frame timer cancelled too late still sends its message; the deltas wait
/// for the timer armed after it.
pub fn a_late_frame_timer_leaves_the_armed_one_its_deltas_test() -> Nil {
  use state <- with_state(Some(live_output.Stream), live_output.Stream)
  let armed = albedo_clock.send_after(state.self, 60_000, Nil)
  let held =
    session_state.State(
      ..state,
      pending_output: [view.Text("run", "m:0:0", "held")],
      output_timer: Some(armed),
    )
  let late = session_state.publish_due(held)
  assert published(late) == #("", "")
  assert late.output_timer == Some(armed)
  process.cancel_timer(armed)
  let fired = albedo_clock.send_after(state.self, 0, Nil)
  let assert Ok(Nil) = process.receive(state.self, 1000)
  let due =
    session_state.publish_due(
      session_state.State(..late, output_timer: Some(fired)),
    )
  assert published(due) == #("held", "")
  assert due.output_timer == None
}
