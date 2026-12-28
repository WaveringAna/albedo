//// Reconfigure a session's extensions without losing its prompt or namespace.

import albedo/assembly/composition/composition
import albedo/assembly/composition/selection
import albedo/observation/events as view
import albedo/platform/bus/bus
import albedo/records/history/prompt_pins
import albedo/records/storage/requests
import albedo/records/turn
import albedo/runtime
import albedo/runtime/state as runtime_state
import albedo/session/history/session_history
import albedo/session/history/session_namespace
import albedo/session/history/session_prompt
import albedo/session/session_state
import albedo_model as types
import albedo_sdk/extension
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}

pub fn change(
  state: session_state.State(message),
  change: selection.Change,
) -> #(session_state.State(message), Result(List(extension.Summary), String)) {
  let #(state, outcome) =
    apply(state, "extensions reloaded", True, fn() {
      runtime.apply_change(state.host, state.info.id, state.info.cwd, change)
    })
  case outcome {
    Error(reason) -> #(state, Error(reason))
    Ok(_) -> #(state, runtime.extension_summaries(state.host, state.info.id))
  }
}

pub type Reloaded {
  Reloaded(loaded_revision: Option(String), warnings: List(String))
}

/// Apply saved choices. The runtime reports the actual surviving kernel even
/// when replacement failed after shutting down the previous namespace.
pub fn reload(
  state: session_state.State(message),
  reason: String,
) -> #(session_state.State(message), Result(Reloaded, String)) {
  apply(state, reason, True, fn() {
    runtime.apply_desired(state.host, state.info.id, state.info.cwd)
  })
}

/// Identity switches use the current prompt immediately, not an old prompt pin.
pub fn refresh_prompts(
  state: session_state.State(message),
) -> session_state.State(message) {
  let #(state, result) =
    apply(state, "persona changed", False, fn() {
      runtime.apply_desired(state.host, state.info.id, state.info.cwd)
    })
  case result {
    Ok(_) -> state
    Error(reason) ->
      session_state.emit(
        state,
        view.error("persona saved, but its runtime reload failed: " <> reason),
      )
  }
}

fn apply(
  state: session_state.State(message),
  reason: String,
  retain_prompt: Bool,
  run: fn() -> runtime_state.Application,
) -> #(session_state.State(message), Result(Reloaded, String)) {
  use <- bool.guard(
    when: turn.running(state.activity) != None || state.booting != None,
    return: #(state, Error("session must be idle to reload")),
  )
  let told = case retain_prompt {
    True -> session_prompt.told_prompt(state)
    False -> Ok(None)
  }
  use told <- told_or_refused(state, told)
  let previous = option.map(told, fn(told) { told.0 })
  let previous_tools = case told {
    Some(#(_, tools)) -> Some(tools)
    None ->
      session_state.composition(state)
      |> option.map(fn(kernel) { requests.tools_hash(runtime.tools(kernel)) })
  }
  case run() {
    runtime_state.ApplyFailed(kernel, error) -> {
      let state = session_state.replace_composition(state, kernel)
      #(reloaded(state), Error(error))
    }
    runtime_state.Applied(kernel, tools, loaded_revision, runtime_warnings) ->
      finish_applied(
        state,
        reason,
        previous,
        previous_tools,
        kernel,
        tools,
        loaded_revision,
        runtime_warnings,
      )
  }
}

/// A reload that cannot tell which prompt the model knows is refused: it could
/// replace one that is still cached.
fn told_or_refused(
  state: session_state.State(message),
  told: Result(told, String),
  next: fn(told) -> #(session_state.State(message), Result(Reloaded, String)),
) -> #(session_state.State(message), Result(Reloaded, String)) {
  case told {
    Ok(told) -> next(told)
    Error(error) -> #(state, Error(error))
  }
}

fn finish_applied(
  state: session_state.State(message),
  reason: String,
  previous: Option(prompt_pins.PinnedPrompt),
  previous_tools: Option(String),
  kernel: Option(runtime.Session),
  tools: List(types.Tool),
  loaded_revision: Option(String),
  runtime_warnings: List(String),
) -> #(session_state.State(message), Result(Reloaded, String)) {
  let state = case kernel {
    Some(kernel) ->
      session_namespace.adopt(
        state,
        kernel,
        session_history.held(state.history),
      )
    None -> state
  }
  let state = session_state.replace_composition(state, kernel)
  let tools_hash = requests.tools_hash(tools)
  let #(state, warnings) = case previous_tools, kernel {
    None, Some(_) -> #(
      session_prompt.reset_prompt_cache(state, reason)
        |> session_prompt.remember_prompt_with(tools),
      [],
    )
    Some(old), _ if old != tools_hash -> {
      let state =
        session_prompt.reset_prompt_cache(state, reason)
        |> session_prompt.remember_prompt_with(tools)
      case session_prompt.record_capability_change(state, reason) {
        Ok(state) -> #(state, [])
        Error(error) -> #(state, [
          "reloaded, but the capability notice could not be saved: " <> error,
        ])
      }
    }
    _, _ ->
      case session_prompt.announce_changed_prompt(state, previous, tools) {
        #(state, session_prompt.NothingToTell) -> #(
          session_state.emit(state, view.note("daemon", reason))
            |> session_prompt.remember_prompt_with(tools),
          [],
        )
        #(state, session_prompt.Told(detail)) -> #(
          session_state.emit(state, view.note("daemon", reason <> detail)),
          [],
        )
        #(state, session_prompt.Untold(error)) -> #(state, [
          "reloaded, but the capability notice could not be saved: " <> error,
        ])
      }
  }
  #(
    reloaded(state),
    Ok(Reloaded(loaded_revision, list.append(warnings, runtime_warnings))),
  )
}

/// A failed refresh must not start a turn with a removed server still callable.
pub fn refresh_settings(
  state: session_state.State(message),
) -> Result(
  session_state.State(message),
  #(session_state.State(message), String),
) {
  case session_state.composition(state) {
    None -> Ok(state)
    Some(prepared) ->
      case
        composition.mcp_pending(prepared.composition, state.home, state.info.id)
      {
        Error(error) -> Error(#(state, error))
        Ok(False) -> Ok(state)
        Ok(True) ->
          case reload(state, "MCP server settings changed") {
            #(state, Ok(_)) -> Ok(state)
            #(state, Error(error)) -> Error(#(state, error))
          }
      }
  }
}

pub fn refresh_requested(
  state: session_state.State(message),
  reason: String,
) -> session_state.State(message) {
  case reload(state, reason) {
    #(state, Ok(_)) -> state
    #(state, Error(error)) ->
      session_state.emit(
        state,
        view.error(reason <> ", but the reload failed: " <> error),
      )
  }
}

fn reloaded(
  state: session_state.State(message),
) -> session_state.State(message) {
  let resources = [
    view.stale_session(state.info.id),
    view.stale_configuration(state.info.id),
    view.stale_catalog(state.info.id),
    view.stale_context(state.info.id),
  ]
  bus.invalidate(
    list.map(resources, fn(data) { data.url }),
    [state.info.id],
    False,
  )
  list.fold(resources, state, session_state.invalidate)
}
