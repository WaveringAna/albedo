//// Which system prompt a session sends when its prompt changes, and the cache
//// accounting that goes with it. The prompt a session sent stays pinned while
//// the provider may hold it: until its cache expires, or compaction rewrites
//// the history it was cached with.

import albedo_sdk/session_info

import albedo/context/provider_request
import albedo/history/conversation
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_history
import albedo/session/session_state
import albedo/session/turn
import albedo/storage/requests
import albedo/usage/usage
import albedo_model as types
import albedo_sdk/context_block.{type ContextBlock}
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A changed prompt invalidates the provider's cached prefix, so the next
/// request uses the current prompt: any pin is released and cached-usage
/// metadata, which described the old prefix, is cleared.
pub fn reset_prompt_cache(
  state: session_state.State(message),
  namespace: String,
) -> session_state.State(message) {
  let ledger = runtime.ledger(state.host)
  let released = conversation.release_prompt_pin(ledger, state.info.id, None)
  // A failed release keeps the pin; the metadata it described is stale either way.
  let pin = case released {
    Ok(_) -> provider_request.Unpinned
    Error(_) -> state.pin
  }
  let state =
    session_state.State(
      ..state,
      pin: pin,
      prepared_head: None,
      latest_usage: None,
    )
  let state =
    session_state.emit(
      state,
      view.note(
        "daemon",
        "extensions reloaded; prompt cache usage reset; " <> namespace,
      ),
    )
  case released, conversation.clear_usage(ledger, state.info.id) {
    Ok(_), Ok(_) -> state
    Error(error), _ | _, Error(error) ->
      session_state.emit(
        state,
        view.error(
          "extensions reloaded but the previous prompt cache state could not be cleared: "
          <> error,
        ),
      )
  }
}

/// A changed tool set uses the current prompt instead of pinning an
/// incompatible prefix. Record the actual adoption in durable history too.
pub fn record_capability_change(
  state: session_state.State(message),
  reason: String,
) -> Result(session_state.State(message), String) {
  let update =
    transcript.note_row(
      "capabilities changed",
      "Session capabilities changed. "
        <> reason
        <> ". The session's tool capabilities were reloaded.\n"
        <> "Call commands.catalog() for the current command and skill catalog.",
    )
  use timestamp <- result.try(conversation.commit_notes(
    runtime.ledger(state.host),
    state.info.id,
    [update],
    session_info.Idle,
  ))
  Ok(session_history.remember(state, [update.0], timestamp))
}

fn context_changes(
  previous: List(ContextBlock),
  current: List(ContextBlock),
) -> String {
  let #(before_append, before) =
    list.partition(previous, fn(block) {
      block.name == context_block.append_system
    })
  let #(after_append, after) =
    list.partition(current, fn(block) {
      block.name == context_block.append_system
    })
  let replaced =
    after
    |> list.filter(fn(block) { !list.contains(before, block) })
    |> list.map(fn(block) {
      "Current context for "
      <> block.name
      <> " (supersedes any earlier version):\n"
      <> context_block.render(block)
    })
  let names = list.map(after, fn(block) { block.name })
  let removed =
    before
    |> list.filter(fn(block) { !list.contains(names, block.name) })
    |> list.map(fn(block) {
      "Context removed: "
      <> block.name
      <> ". Its earlier instructions and catalog no longer apply."
    })
  let append_change = case before_append == after_append {
    True -> []
    False ->
      case after_append {
        [] -> ["APPEND_SYSTEM.md no longer applies."]
        _ -> [
          "Current APPEND_SYSTEM.md (supersedes earlier contents):\n"
          <> string.join(list.map(after_append, context_block.render), "\n\n"),
        ]
      }
  }
  list.append(list.append(replaced, removed), append_change)
  |> string.join("\n\n")
}

fn changes(previous: String, current: String) -> String {
  use <- bool.guard(when: previous == current, return: "")
  "Current system instructions (supersede earlier system instructions):\n"
  <> current
  <> "\n\n"
}

/// Saves the prompt the model now knows the session by, so a composition
/// prepared afresh can be compared against it.
fn remember_prompt(
  state: session_state.State(message),
) -> session_state.State(message) {
  case session_state.composition(state) {
    Some(kernel) -> remember_prompt_with(state, runtime.tools(kernel))
    None -> state
  }
}

/// `remember_prompt` for a composition that offers `tools`. A reload that
/// leaves no kernel running still knows the tools it applied; without this
/// the kernel that later arrives finds the old prompt saved and announces
/// the change a second time.
pub fn remember_prompt_with(
  state: session_state.State(message),
  tools: List(types.Tool),
) -> session_state.State(message) {
  case runtime.peek_prompt(state.host, state.info.id) {
    Some(#(instructions, context)) -> {
      let #(ledger, session) = #(runtime.ledger(state.host), state.info.id)
      let prompt = conversation.PinnedPrompt(instructions, context)
      let tools = requests.tools_hash(tools)
      session_state.write_then(
        state,
        fn() { conversation.remember_prompt(ledger, session, prompt, tools) },
        fn(state, saved) {
          case saved {
            Ok(_) -> state
            Error(error) ->
              session_state.emit(
                state,
                view.error("the session prompt could not be saved: " <> error),
              )
          }
        },
      )
    }
    None -> state
  }
}

/// The prompt the model was last told about and its tools' hash. The saved one
/// decides, read behind the writes still queued: a loaded composition can hold
/// a change whose note was never saved, and a session opened again holds none.
pub fn told_prompt(
  state: session_state.State(message),
) -> Result(Option(#(conversation.PinnedPrompt, String)), String) {
  // Bound first: the read runs in the writer's process, which would otherwise
  // be sent the whole state.
  let id = state.info.id
  let known =
    store.query(runtime.ledger(state.host), conversation.known_prompt_in(_, id))
  case known {
    Ok(Some(known)) -> Ok(Some(known))
    Ok(None) -> Ok(loaded_prompt(state))
    Error(error) ->
      Error("the saved session prompt could not be read: " <> error)
  }
}

/// The loaded composition's prompt and its tools' hash.
pub fn loaded_prompt(
  state: session_state.State(message),
) -> Option(#(conversation.PinnedPrompt, String)) {
  use prompt <- option.then(current_prompt(state))
  use kernel <- option.map(session_state.composition(state))
  #(prompt, requests.tools_hash(runtime.tools(kernel)))
}

fn current_prompt(
  state: session_state.State(message),
) -> Option(conversation.PinnedPrompt) {
  runtime.peek_prompt(state.host, state.info.id)
  |> option.map(fn(prompt) { conversation.PinnedPrompt(prompt.0, prompt.1) })
}

/// What became of a changed prompt.
pub type Announced {
  /// There was no change to tell, or no history to tell it in.
  NothingToTell
  /// The model is told; `detail` says which prompt is sent, for people.
  Told(detail: String)
  /// The note could not be saved, so the model is told the next time its
  /// saved prompt is compared, and is sent what it knows until then.
  Untold(error: String)
}

/// A kernel arrived, maybe with a composition prepared afresh after a daemon
/// restart or an unload, which read its context again. The model still knows
/// the prompt it was last told: an unchanged one needs nothing, a changed one
/// with the same tools is announced as a live reload would be, and a changed
/// tool set misses the cache anyway, so the current prompt is used.
pub fn reconcile_prompt(
  state: session_state.State(message),
) -> session_state.State(message) {
  let known =
    conversation.known_prompt(runtime.ledger(state.host), state.info.id)
  case known, current_prompt(state), session_state.composition(state) {
    Error(error), _, _ ->
      session_state.emit(
        state,
        view.error("the saved session prompt could not be read: " <> error),
      )
    Ok(Some(#(known, known_tools))), Some(current), Some(kernel) -> {
      let tools = runtime.tools(kernel)
      let same_tools = known_tools == requests.tools_hash(tools)
      case same_tools, state.pin {
        True, _ if known == current -> state
        True, _ ->
          announce_changed_prompt(state, Some(known), tools)
          |> report_unloaded_change
        False, provider_request.Pinned(..) ->
          replace_prompt(state, current, tools) |> report_unloaded_change
        False, provider_request.Unpinned -> remember_prompt(state)
      }
    }
    Ok(_), _, _ -> remember_prompt(state)
  }
}

fn report_unloaded_change(
  announced: #(session_state.State(message), Announced),
) -> session_state.State(message) {
  case announced {
    #(state, NothingToTell) -> remember_prompt(state)
    #(state, Told(detail)) ->
      session_state.emit(
        state,
        view.note(
          "daemon",
          "the session prompt changed while unloaded" <> detail,
        ),
      )
    #(state, Untold(error)) ->
      session_state.emit(
        state,
        view.error(
          "the session prompt changed while unloaded, but the capability notice could not be saved: "
          <> error,
        ),
      )
  }
}

/// Before a turn: once the provider can hold nothing under the pin, the
/// current prompt costs no more to send than the pinned one, so it is used.
pub fn release_expired_pin(
  state: session_state.State(message),
  tools: List(types.Tool),
) -> session_state.State(message) {
  use <- bool.guard(when: state.pin == provider_request.Unpinned, return: state)
  let released =
    current_prompt(state)
    |> option.then(replace_cold_prompt(state, _, tools))
  case released {
    None | Some(#(_, NothingToTell)) -> state
    Some(#(state, Told(detail))) ->
      session_state.emit(state, view.note("daemon", "turn started" <> detail))
    Some(#(state, Untold(error))) ->
      session_state.emit(
        state,
        view.error(
          "the prompt cache expired, but the current system prompt could not be adopted: "
          <> error,
        ),
      )
  }
}

/// Tells the model what changed since `previous`, the prompt it was last told
/// about. The prompt it was sent stays pinned while the provider may hold it,
/// else the current one replaces it.
pub fn announce_changed_prompt(
  state: session_state.State(message),
  previous: Option(conversation.PinnedPrompt),
  tools: List(types.Tool),
) -> #(session_state.State(message), Announced) {
  case previous, current_prompt(state) {
    Some(previous), Some(current) if previous != current ->
      announce_change(state, previous, current, tools)
    _, _ -> #(state, NothingToTell)
  }
}

fn announce_change(
  state: session_state.State(message),
  previous: conversation.PinnedPrompt,
  current: conversation.PinnedPrompt,
  tools: List(types.Tool),
) -> #(session_state.State(message), Announced) {
  let ledger = storage.host(runtime.ledger(state.host))
  let empty = case history.snapshot(ledger, state.info.id) {
    Ok(boundary) -> boundary.upper <= 0
    Error(_) -> False
  }
  use <- bool.guard(when: empty, return: #(state, NothingToTell))
  // Held before anything is saved: a prompt the model was not told about must
  // not be sent, or cached, when saving fails.
  let #(state, held) = hold_prompt(state, previous)
  replace_cold_prompt(state, current, tools)
  |> option.lazy_unwrap(fn() {
    pin_prompt(state, held, previous, current, tools)
  })
}

/// Pins what the session sends now, which is `previous` unless an older prompt
/// is pinned already. Answers the pin to save.
fn hold_prompt(
  state: session_state.State(message),
  previous: conversation.PinnedPrompt,
) -> #(session_state.State(message), conversation.PinChange) {
  let #(prompt, head) = case state.pin {
    provider_request.Pinned(prompt, head) -> #(prompt, head)
    provider_request.Unpinned -> #(previous, state.prepared_head)
  }
  let head = option.unwrap(head, 0)
  #(
    session_state.State(
      ..state,
      pin: provider_request.Pinned(prompt, Some(head)),
    ),
    conversation.Pin(prompt, head),
  )
}

/// Saves the held prompt's pin and quotes what changed in a note.
fn pin_prompt(
  state: session_state.State(message),
  held: conversation.PinChange,
  previous: conversation.PinnedPrompt,
  current: conversation.PinnedPrompt,
  tools: List(types.Tool),
) -> #(session_state.State(message), Announced) {
  let body =
    "\nSession capabilities changed. The system prompt stays as it was sent until its cache expires or the history is compacted. This update is current.\n"
    <> changes(previous.instructions, current.instructions)
    <> context_changes(previous.context, current.context)
    <> "\nCall commands.catalog() for the current command and skill catalog.\n"
  case save_update(state, held, current, tools, body) {
    Error(error) -> #(state, Untold(error))
    Ok(saved) -> #(
      option.unwrap(saved, state),
      Told(
        "; the cached system prompt remains until its cache expires or the history is compacted",
      ),
    )
  }
}

const superseded =
  "\nSession capabilities changed. The system prompt is current and supersedes earlier capability updates.\n"

/// Sends `current` from the next request on, whatever is cached. Notes already
/// in history quote older prompts, so one more says that they no longer hold.
fn replace_prompt(
  state: session_state.State(message),
  current: conversation.PinnedPrompt,
  tools: List(types.Tool),
) -> #(session_state.State(message), Announced) {
  case save_update(state, conversation.Release, current, tools, superseded) {
    Error(error) -> #(state, Untold(error))
    Ok(saved) -> #(
      unpinned(option.unwrap(saved, state)),
      Told("; the current system prompt is used"),
    )
  }
}

/// `replace_prompt` once the provider can hold nothing of the prompt this
/// session sent, or `None` while it may. A running turn keeps sending the
/// prompt it started with, so that one is never replaced.
fn replace_cold_prompt(
  state: session_state.State(message),
  current: conversation.PinnedPrompt,
  tools: List(types.Tool),
) -> Option(#(session_state.State(message), Announced)) {
  use <- bool.guard(when: turn.running(state.activity) != None, return: None)
  let #(ledger, now) = #(runtime.ledger(state.host), usage.now())
  case conversation.prompt_warm(ledger, state.info.id, now) {
    Ok(True) | Error(_) -> None
    Ok(False) -> {
      let release = conversation.ReleaseIfCold(now)
      case save_update(state, release, current, tools, superseded) {
        Error(error) -> Some(#(state, Untold(error)))
        // Something sent the old prompt since it was found cold.
        Ok(None) -> None
        Ok(Some(state)) ->
          Some(#(
            unpinned(state),
            Told(
              "; the old system prompt was no longer cached, so the current one is used",
            ),
          ))
      }
    }
  }
}

fn unpinned(
  state: session_state.State(message),
) -> session_state.State(message) {
  session_state.State(..state, pin: provider_request.Unpinned)
}

/// The state with the note in its history, or `None` when `pin` was
/// `ReleaseIfCold` and the prompt was still warm, so nothing was saved.
fn save_update(
  state: session_state.State(message),
  pin: conversation.PinChange,
  current: conversation.PinnedPrompt,
  tools: List(types.Tool),
  body: String,
) -> Result(Option(session_state.State(message)), String) {
  let update = transcript.note_row("capabilities changed", body)
  use timestamp <- result.map(conversation.append_capability_update(
    runtime.ledger(state.host),
    state.info.id,
    pin,
    #(current, requests.tools_hash(tools)),
    update,
  ))
  option.map(timestamp, session_history.remember(state, [update.0], _))
}
