//// Parent-requested model changes, applied only between provider requests.
//// A change that hands the session to another profile's external agent is
//// applied only between turns: a model can go on from the transcript
//// midway through a turn, and an agent's conversation cannot.

import albedo/history/conversation
import albedo/model_loop/loop
import albedo/observation/events as view
import albedo/refusal
import albedo/runtime
import albedo/session/session_configuration
import albedo/session/session_configure
import albedo/session/session_history
import albedo/session/session_provider
import albedo/session/session_state
import albedo/session/turn
import albedo/storage/mail
import albedo/usage/usage
import albedo_sdk/extension
import albedo_sdk/letter as mail_value
import albedo_sdk/transcript
import gleam/option.{type Option, None, Some}
import gleam/result

pub fn queue(
  state: session_state.State(message),
  caller: String,
  provider: String,
  model: String,
  tier: Option(String),
) -> #(session_state.State(message), Result(Bool, String)) {
  let pending =
    conversation.PendingSwitch(
      caller,
      provider,
      model,
      target_tier(state, provider, model, tier),
    )
  case session_configure.validate_switch(state, pending) {
    Error(error) -> #(state, Error(refusal.explain(error)))
    Ok(_) -> {
      let state = session_state.State(..state, pending_switch: Some(pending))
      case turn.running(state.activity) != None || state.booting != None {
        True -> {
          let _saved =
            conversation.save_pending_switch(
              runtime.ledger(state.host),
              state.info.id,
              pending,
            )
          #(told_waiting(state), Ok(True))
        }
        False -> {
          let #(state, applied) = apply(state, pending)
          let _cleared =
            conversation.clear_pending_switch(
              runtime.ledger(state.host),
              state.info.id,
            )
          #(
            session_state.State(..state, pending_switch: None),
            result.replace(applied, False),
          )
        }
      }
    }
  }
}

/// The tier a switch to `model` leaves the session on: the one it names, or
/// the one the session has, or is about to, while the model stays the same.
fn target_tier(
  state: session_state.State(message),
  provider: String,
  model: String,
  named: Option(String),
) -> Option(String) {
  let #(from, tier) = case state.pending_switch {
    Some(queued) -> #(#(queued.provider, queued.model), queued.tier)
    None -> #(#(state.info.provider, state.info.model), state.info.tier)
  }
  case named {
    Some(_) -> session_configuration.chosen_tier(named)
    None if from == #(provider, model) -> tier
    None -> None
  }
}

/// Whether the queued switch waits for the running turn to end before it
/// is applied (`session_provider.starts_agent`).
pub fn waits_for_turn(state: session_state.State(message)) -> Bool {
  case state.pending_switch {
    Some(pending) ->
      session_provider.starts_agent(
        state.host,
        state.home,
        state.info,
        pending.provider,
      )
    None -> False
  }
}

/// `state` after telling whoever watches that the switch just queued waits
/// for the turn's end, when it does.
fn told_waiting(
  state: session_state.State(message),
) -> session_state.State(message) {
  case state.pending_switch, waits_for_turn(state) {
    Some(pending), True ->
      session_state.emit(
        state,
        view.note(
          "daemon",
          "the switch to "
            <> described(pending.provider, pending.model, pending.tier)
            <> " applies when this turn ends: an external agent runs that profile, and a turn stays with whoever began it",
        ),
      )
    _, _ -> state
  }
}

pub fn apply_pending(
  state: session_state.State(message),
) -> #(session_state.State(message), Option(loop.Selection)) {
  case state.pending_switch {
    None -> #(state, None)
    Some(pending) -> {
      let state = session_state.State(..state, pending_switch: None)
      let #(state, applied) = apply(state, pending)
      let _cleared =
        conversation.clear_pending_switch(
          runtime.ledger(state.host),
          state.info.id,
        )
      case applied {
        Ok(selection) -> #(state, Some(selection))
        Error(error) -> {
          // Posting is durable; dispatching must not call another actor here.
          let _posted =
            mail.post(
              runtime.ledger(state.host),
              mail.new_id(),
              pending.caller,
              Some(state.info.id),
              "model switch",
              mail_value.Message,
              "Model switch to "
                <> described(pending.provider, pending.model, pending.tier)
                <> " was not applied: "
                <> error
                <> ". The session kept its previous model.",
            )
          mail.waiting()
          #(state, None)
        }
      }
    }
  }
}

fn described(provider: String, model: String, tier: Option(String)) -> String {
  let name = provider <> "/" <> model
  case tier {
    Some(tier) -> name <> " (tier " <> tier <> ")"
    None -> name
  }
}

fn apply(
  state: session_state.State(message),
  pending: conversation.PendingSwitch,
) -> #(session_state.State(message), Result(loop.Selection, String)) {
  let prepared = {
    use #(loaded, provider, candidate) <- result.try(
      session_configure.validate_switch(state, pending)
      |> result.map_error(refusal.explain),
    )
    use upstream <- result.try(
      runtime.upstream(
        state.host,
        state.info.id,
        state.home,
        pending.provider,
        provider.extension,
        pending.model,
        provider.protocol,
        candidate.effort,
        candidate.tier,
        candidate.fast,
        candidate.cyber_access,
      )
      |> result.map_error(runtime.upstream_error_text),
    )
    use inputs <- result.try(session_history.projected_entries(
      loaded.history,
      pending.provider,
      provider.protocol,
    ))
    Ok(#(loaded, upstream, inputs))
  }
  case prepared {
    Error(error) -> #(state, Error(error))
    Ok(#(loaded, upstream, inputs)) ->
      commit_switch(state, loaded, pending, upstream, inputs)
  }
}

fn commit_switch(
  state: session_state.State(message),
  loaded: session_state.State(message),
  pending: conversation.PendingSwitch,
  upstream: extension.Upstream,
  inputs: List(transcript.Entry),
) -> #(session_state.State(message), Result(loop.Selection, String)) {
  let note =
    transcript.note_row(
      "model switched",
      "Your parent switched this session from "
        <> described(state.info.provider, state.info.model, state.info.tier)
        <> " to "
        <> described(pending.provider, pending.model, pending.tier)
        <> "; continue the task.",
    )
  let timestamp = usage.now()
  let #(changed, outcome) =
    session_configure.change(
      loaded,
      session_configure.SwitchModel(pending, note, timestamp),
    )
  case outcome {
    Error(error) -> #(state, Error(refusal.explain(error)))
    Ok(saved) -> {
      let changed =
        session_state.State(..changed, safety_halted: None)
        |> session_history.remember([note.0], timestamp)
      let changed = case turn.running(changed.activity) {
        None -> changed
        Some(_) -> session_state.State(..changed, history: None)
      }
      #(
        changed,
        Ok(
          loop.Selection(
            saved.model,
            upstream.resolved_effort,
            saved.provider_profile,
            upstream,
            [
              transcript.Entry(
                note.0,
                Some(timestamp),
                None,
                None,
                None,
                None,
                True,
              ),
              ..inputs
            ],
          ),
        ),
      )
    }
  }
}
