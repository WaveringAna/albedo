//// Changes of a session's model, effort and tier that wait for its next
//// provider request: a parent's switch, the model's own choice of effort or
//// tier, and a person's while a turn runs. There is one queued change. A newer
//// one replaces the fields it names and leaves the rest queued.
//// A change that hands the session to another profile's external agent, or
//// that such an agent has to open a turn with, is applied only between turns:
//// a model can go on from the transcript midway through a turn, and an agent's
//// conversation cannot.

import albedo/history/conversation
import albedo/model_loop/loop
import albedo/observation/events as view
import albedo/refusal.{type Refusal}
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
import albedo_sdk/session_info
import albedo_sdk/transcript
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Queue `change`, or apply it now when the session rests. Answers whether it
/// waits. Choosing what the session already runs on takes a queued choice back.
pub fn queue(
  state: session_state.State(message),
  change: conversation.PendingSwitch,
) -> #(session_state.State(message), Result(Bool, Refusal)) {
  let pending = merged(state, change)
  case session_configure.validate_pending(state, pending) {
    Error(error) -> #(state, Error(error))
    Ok(_) if pending == conversation.no_switch -> #(
      cleared(state) |> changed,
      Ok(False),
    )
    Ok(_) ->
      case session_configure.is_session_busy(state) {
        True -> {
          let state =
            session_state.State(..state, pending_switch: Some(pending))
          let _saved =
            conversation.save_pending_switch(
              runtime.ledger(state.host),
              state.info.id,
              pending,
            )
          #(told_waiting(state) |> changed, Ok(True))
        }
        False -> {
          let #(state, applied) = apply(state, pending)
          #(cleared(state), result.replace(applied, False))
        }
      }
  }
}

/// Whether a choice made now belongs in the queue.
pub fn queues(state: session_state.State(message)) -> Bool {
  session_configure.is_session_busy(state) || state.pending_switch != None
}

/// The queued change once `change` is added. A queued tier belongs to the model
/// it was chosen for.
fn merged(
  state: session_state.State(message),
  change: conversation.PendingSwitch,
) -> conversation.PendingSwitch {
  let queued = option.unwrap(state.pending_switch, conversation.no_switch)
  let current = #(state.info.provider, state.info.model)
  let target = fn(model: Option(conversation.Asked(#(String, String)))) {
    option.map(model, fn(model) { model.value }) |> option.unwrap(current)
  }
  let model = option.or(change.model, queued.model)
  let queued_tier = case target(model) == target(queued.model) {
    True -> queued.tier
    False -> None
  }
  let effort = option.or(change.effort, queued.effort)
  let tier =
    option.or(change.tier, queued_tier)
    |> option.map(fn(tier) {
      conversation.Asked(
        ..tier,
        value: session_configuration.chosen_tier(tier.value),
      )
    })
  case model {
    Some(_) -> conversation.PendingSwitch(model:, effort:, tier:)
    None ->
      conversation.PendingSwitch(
        model:,
        effort: unless_current(effort, state.info.effort),
        tier: unless_current(tier, state.info.tier),
      )
  }
}

fn unless_current(
  asked: Option(conversation.Asked(value)),
  current: value,
) -> Option(conversation.Asked(value)) {
  case asked {
    Some(asked) if asked.value == current -> None
    _ -> asked
  }
}

fn cleared(
  state: session_state.State(message),
) -> session_state.State(message) {
  let _cleared =
    conversation.clear_pending_switch(runtime.ledger(state.host), state.info.id)
  session_state.State(..state, pending_switch: None)
}

/// Clients show what is queued, so they read the session again.
fn changed(
  state: session_state.State(message),
) -> session_state.State(message) {
  session_state.invalidate(
    state,
    view.StaleSession,
    "/sessions/" <> state.info.id,
  )
}

/// Whether the queued change waits for the running turn to end before it
/// is applied.
pub fn waits_for_turn(state: session_state.State(message)) -> Bool {
  case state.pending_switch {
    Some(conversation.PendingSwitch(
      model: Some(conversation.Asked(value: #(profile, _), ..)),
      ..,
    ))
      if profile != state.info.provider
    ->
      session_provider.starts_agent(state.host, state.home, state.info, profile)
    Some(conversation.PendingSwitch(effort:, tier:, ..)) ->
      { effort != None || tier != None }
      && session_provider.runs_agent(state.host, state.home, state.info)
    None -> False
  }
}

/// `state` after telling whoever watches that the change just queued waits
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
            <> described(pending)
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
      let #(state, applied) =
        apply(session_state.State(..state, pending_switch: None), pending)
      let state = cleared(state)
      case applied {
        Ok(selection) -> #(state, Some(selection))
        Error(error) -> #(
          told_refused(state, pending, refusal.explain(error)) |> changed,
          None,
        )
      }
    }
  }
}

/// Tells everyone who asked for part of `pending` that none of it applied.
fn told_refused(
  state: session_state.State(message),
  pending: conversation.PendingSwitch,
  reason: String,
) -> session_state.State(message) {
  let text =
    "Switch to "
    <> described(pending)
    <> " was not applied: "
    <> reason
    <> ". The session kept its previous model, effort and tier."
  let askers =
    [
      option.map(pending.model, fn(asked) { asked.by }),
      option.map(pending.effort, fn(asked) { asked.by }),
      option.map(pending.tier, fn(asked) { asked.by }),
    ]
    |> option.values
    |> list.unique
  use state, asker <- list.fold(askers, state)
  case asker {
    conversation.Person -> session_state.emit(state, view.note("daemon", text))
    conversation.Agent(session) -> {
      // Posting is durable; dispatching must not call another actor here.
      let _posted =
        mail.post(
          runtime.ledger(state.host),
          mail.new_id(),
          session,
          Some(state.info.id),
          "model switch",
          mail_value.Message,
          text,
        )
      mail.waiting()
      state
    }
  }
}

fn described(pending: conversation.PendingSwitch) -> String {
  [
    option.map(pending.model, fn(model) {
      model.value.0 <> "/" <> model.value.1
    }),
    option.map(pending.effort, fn(effort) {
      "effort " <> or_default(effort.value)
    }),
    option.map(pending.tier, fn(tier) { "tier " <> or_default(tier.value) }),
  ]
  |> option.values
  |> string.join(", ")
}

fn or_default(value: Option(String)) -> String {
  option.unwrap(value, "default")
}

/// What the model reads at the request the change applies to.
fn announcement(
  info: session_info.Info,
  pending: conversation.PendingSwitch,
) -> String {
  let who = fn(asker) {
    case asker {
      conversation.Person -> "The user"
      conversation.Agent(session) if session == info.id -> "You"
      conversation.Agent(_) -> "Your parent"
    }
  }
  [
    option.map(pending.model, fn(model) {
      who(model.by)
      <> " switched this session from "
      <> info.provider
      <> "/"
      <> info.model
      <> " to "
      <> model.value.0
      <> "/"
      <> model.value.1
    }),
    option.map(pending.effort, fn(effort) {
      who(effort.by) <> " set your effort to " <> or_default(effort.value)
    }),
    option.map(pending.tier, fn(tier) {
      who(tier.by) <> " set your tier to " <> or_default(tier.value)
    }),
  ]
  |> option.values
  |> string.join(". ")
  |> string.append("; continue the task.")
}

fn apply(
  state: session_state.State(message),
  pending: conversation.PendingSwitch,
) -> #(session_state.State(message), Result(loop.Selection, Refusal)) {
  let prepared = {
    use #(loaded, provider, candidate) <- result.try(
      session_configure.validate_pending(state, pending),
    )
    use upstream <- result.try(
      runtime.upstream(
        state.host,
        state.info.id,
        state.home,
        candidate.provider_profile,
        provider.extension,
        candidate.model,
        provider.protocol,
        candidate.effort,
        candidate.tier,
        candidate.fast,
        candidate.cyber_access,
      )
      |> result.map_error(runtime.upstream_error_text)
      |> refusal.storage,
    )
    use inputs <- result.map(
      session_history.projected_entries(
        loaded.history,
        candidate.provider_profile,
        provider.protocol,
      )
      |> refusal.storage,
    )
    #(loaded, upstream, inputs)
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
) -> #(session_state.State(message), Result(loop.Selection, Refusal)) {
  let note =
    transcript.note_row(
      case pending.model {
        Some(_) -> "model switched"
        None -> "settings changed"
      },
      announcement(state.info, pending),
    )
  let timestamp = usage.now()
  let #(changed, outcome) =
    session_configure.change(
      loaded,
      session_configure.ApplyPending(pending, note, timestamp),
    )
  case outcome {
    Error(error) -> #(state, Error(error))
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
