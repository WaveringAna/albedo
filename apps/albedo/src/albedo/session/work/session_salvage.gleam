//// What a turn leaves unfinished when it stops or its stream breaks: the
//// text and thinking it streamed, a result for every call nothing answered,
//// and a note saying where and why it stopped. All of it is committed, so the
//// transcript keeps what happened and the model can go on from it.

import albedo_sdk/session_info

import albedo/agent/model_loop/runaway
import albedo/kernel/commands/tool_progress
import albedo/observation/active_output
import albedo/platform/settings/repetition
import albedo/records/history/conversation
import albedo/records/storage/active_output_store
import albedo/records/turn
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/session_state
import albedo_bytes/scalars
import albedo_env/log
import albedo_model as types
import albedo_sdk/projection
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Ending {
  /// The user stopped the turn.
  Stopped
  /// The turn failed with this error.
  Failed(String)
  /// The stream broke and the turn goes on after this note.
  CutOff(String)
}

/// What a salvage committed, and when.
pub type Salvaged {
  Salvaged(
    inputs: List(types.Input),
    thought_ms: Option(Int),
    timestamp: Int,
    boundary: conversation.Snapshot,
    entries: List(transcript.Entry),
  )
}

/// Gathers what `run` left unfinished from the session now, and returns the
/// write that commits it, for the store's writer: it answers what it wrote,
/// or nothing when nothing was left, unless the user stopped the turn. The
/// write captures what it needs, never the state.
pub fn gather(
  state: session_state.State(message),
  run: turn.Run,
  ending: Ending,
) -> #(session_state.State(message), fn() -> Result(Option(Salvaged), String)) {
  let state = session_state.flush_output(state)
  let ledger = runtime.ledger(state.host)
  let session = state.info.id
  let provider = state.info.provider
  let cut_off =
    list.append(run.cut_off, tool_progress.generating(state.tool_progress))
    |> list.unique
  // Spill storage that failed loses the streamed text, not the rest.
  let segments =
    active_output.contents(state.active_output) |> result.unwrap([])
  let run_id = run.id
  let started = run.started
  #(state, fn() {
    use calls <- result.try(conversation.unanswered_calls(
      ledger,
      session,
      run_id,
    ))
    use partial <- result.try(partial(segments))
    let kept = list.append(list.map(calls, answer(_, started)), partial)
    let note = note(ending, cut_off, kept != [])
    case
      list.append(kept, option.values([option.map(note, fn(note) { note.0 })]))
    {
      [] -> Ok(None)
      inputs -> {
        let thought_ms = thought_ms(segments)
        use #(timestamp, entries) <- result.try(conversation.commit_response(
          ledger,
          session,
          inputs,
          session_info.Model,
          Some(provider),
          thought_ms,
          run_id,
          None,
          conversation.Follow(
            ..conversation.no_follow,
            kinds: option.values([
              option.map(note, fn(note) { #(list.length(kept), note.1) }),
            ]),
          ),
        ))
        use boundary <- result.try(conversation.committed_snapshot(
          ledger,
          session,
        ))
        Ok(Some(Salvaged(inputs, thought_ms, timestamp, boundary, entries)))
      }
    }
  })
}

/// The session's history once a salvage committed.
pub fn remember(
  state: session_state.State(message),
  salvaged: Option(Salvaged),
) -> session_state.State(message) {
  case salvaged {
    None -> state
    Some(Salvaged(inputs, thought_ms, timestamp, boundary, _entries)) ->
      session_history.remember_response_committed(
        state,
        inputs,
        timestamp,
        thought_ms,
        boundary,
        None,
      )
  }
}

/// Recovers the text and thinking a crashed response had written down for
/// `info.id` at `high_water` into the transcript, clearing recovery files only
/// once the commit lands.
pub fn recover_crashed(
  ledger: store.Store,
  home: String,
  info: conversation.Info,
  high_water: Int,
) -> Bool {
  let found = active_output.recover(home, info.id, high_water)
  let segments =
    list.map(found.segments, fn(segment) { #(segment.0, segment.1, None) })
  case partial(segments) {
    Ok([]) -> {
      active_output.finish_recovery(home, info.id, found.ids)
      False
    }
    Error(reason) -> {
      log.warning("crash output recovery skipped: " <> reason)
      False
    }
    Ok(inputs) ->
      case
        conversation.commit_from(
          ledger,
          info.id,
          inputs,
          info.stage,
          Some(info.provider),
        )
      {
        Ok(_) -> {
          active_output.finish_recovery(home, info.id, found.ids)
          True
        }
        Error(reason) -> {
          log.warning("crash output recovery failed: " <> reason)
          False
        }
      }
  }
}

/// The streamed text and thinking as one unfinished assistant item, without
/// the repeats that end a looping stream.
fn partial(
  segments: List(#(active_output_store.OutputKind, String, Option(Int))),
) -> Result(List(types.Input), String) {
  case
    joined(segments, active_output_store.Text),
    joined(segments, active_output_store.Thinking)
  {
    "", "" -> Ok([])
    text, thinking ->
      projection.unfinished_output(text, thinking)
      |> result.map(fn(item) { [types.Replay(item)] })
  }
}

fn joined(
  segments: List(#(active_output_store.OutputKind, String, Option(Int))),
  kind: active_output_store.OutputKind,
) -> String {
  segments
  |> list.filter_map(fn(segment) {
    case segment.0 == kind {
      True -> Ok(segment.1)
      False -> Error(Nil)
    }
  })
  |> string.concat
  |> runaway.trim(repetition.text_limit())
}

/// The longest the model thought in any streamed thinking segment.
fn thought_ms(
  segments: List(#(active_output_store.OutputKind, String, Option(Int))),
) -> Option(Int) {
  segments
  |> list.filter_map(fn(segment) { option.to_result(segment.2, Nil) })
  |> list.max(int.compare)
  |> option.from_result
}

/// A result for a call nothing answered: the one the tool gate let start
/// may have had effects; the others never ran.
fn answer(call: types.ToolCall, started: Option(String)) -> types.Input {
  let message = case started == Some(call.id) {
    True ->
      "the turn stopped before this call returned. It may have had effects; inspect them before any retry."
    False -> "not run: the turn stopped before this call started."
  }
  types.ToolOutput(
    call.id,
    json.to_string(json.object([#("error", json.string(message))])),
    [],
  )
}

/// The note that says where the response stopped and why. Only a stop the
/// user asked for gets one when nothing was left behind.
fn note(
  ending: Ending,
  cut_off: List(String),
  kept: Bool,
) -> Option(#(types.Input, transcript.Kind)) {
  let said = case ending, kept {
    Stopped, _ -> Some("The user stopped this response here.")
    CutOff(said), True -> Some(said)
    Failed(error), True ->
      Some("This response stopped here: " <> bounded(error))
    Failed(_), False | CutOff(_), False -> None
  }
  use said <- option.map(said)
  let body = said <> unwritten(cut_off)
  #(
    types.User("<system-note>" <> body <> "</system-note>"),
    transcript.Note("note", body),
  )
}

fn unwritten(tools: List(String)) -> String {
  case tools {
    [] -> ""
    [tool] ->
      " A call to " <> tool <> " was still being written and did not run."
    tools ->
      " Calls to "
      <> string.join(tools, ", ")
      <> " were still being written and did not run."
  }
}

fn bounded(error: String) -> String {
  use <- bool.guard(when: scalars.length(error) <= 500, return: error)
  scalars.take(error, 500) <> "…"
}
