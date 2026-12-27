//// Session-side checks for automatic failover. The controller refuses entry
//// while sealing. The barrier runs on the actor after any earlier admission.

import albedo/platform/mesh/control
import albedo/platform/mesh/fence
import albedo/platform/refusal.{type Refusal}
import albedo/records/side_question
import albedo/records/storage/submission
import albedo/records/turn
import albedo/session/session_state.{type State}
import albedo_sdk/session_info
import gleam/bool
import gleam/dict
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set

pub type Checkpoint {
  Enroll
  Reseal(generation: String)
  Review
}

pub fn checkpoint(
  generation: Option(String),
  acknowledged: Bool,
) -> Result(Checkpoint, String) {
  case generation, acknowledged {
    None, False -> Ok(Enroll)
    Some(actor), False -> Ok(Reseal(actor))
    None, True -> Ok(Review)
    Some(_), True -> Error("a review cannot seal an actor generation")
  }
}

fn enter(state: State(m)) -> Result(Bool, Refusal) {
  fence.enter(state.home, state.info.id, state.generation, control.exchange(
    state.home,
    _,
  ))
}

fn blocked_stage(state: State(m)) -> Bool {
  case state.activity {
    turn.Interrupted -> state.info.stage != session_info.Interrupted
    _ -> False
  }
}

pub fn admit(
  state: State(m),
  input: submission.Submission,
) -> Result(State(m), Refusal) {
  use <- bool.guard(
    state.reservation == session_state.Interrupted,
    Error(refusal.Unavailable(fence.restricted)),
  )
  case input.source, blocked_stage(state) {
    submission.Chat, False -> {
      use reserved <- result.map(enter(state))
      case reserved {
        True -> session_state.reserve(state)
        False -> state
      }
    }
    _, _ -> fence.local(state.home, state.info.id) |> result.replace(state)
  }
}

/// A queued callback cannot acquire a reservation. Only the actor that took
/// a person's message may proceed, with confirmation from the same owner.
pub fn executing(state: State(m)) -> Result(Nil, String) {
  case state.reservation {
    session_state.Reserved(_) -> {
      use granted <- result.try(
        enter(state)
        |> result.map_error(refusal.explain),
      )
      use <- bool.guard(!granted, Error(fence.restricted))
      Ok(Nil)
    }
    session_state.Interrupted | session_state.Sealed -> Error(fence.restricted)
    session_state.Unreserved ->
      fence.local(state.home, state.info.id)
      |> result.map_error(refusal.explain)
  }
}

pub fn finished(state: State(m)) -> State(m) {
  case state.reservation, state.results_settled {
    session_state.Reserved(_), True ->
      session_state.retire_inputs(
        state,
        turn.operations(state.active_submissions),
      )
    session_state.Reserved(_), False ->
      session_state.interrupt_reservation(state)
    _, _ -> state
  }
}

fn settled(state: State(m), expected: Checkpoint) -> Bool {
  use <- bool.guard(has_reserved_inputs(state.reservation), False)
  case expected, state.reservation {
    Enroll, session_state.Unreserved -> state.activity == turn.Resting
    Review, _ -> !blocked_stage(state)
    Reseal(generation), session_state.Reserved(_)
    | Reseal(generation), session_state.Sealed
    -> state.generation == generation && state.results_settled
    _, _ -> False
  }
}

fn has_reserved_inputs(reservation: session_state.Reservation) -> Bool {
  case reservation {
    session_state.Reserved(ids) -> set.size(ids) != 0
    _ -> False
  }
}

fn pending(state: State(m)) -> Bool {
  case state {
    session_state.State(
      admitting: 0,
      writing: 0,
      finishing: False,
      active_submissions: [],
      pending_switch: None,
      pending_agent_close: None,
      start_pending: False,
      workspace_probe: None,
      boot_ticket: None,
      title_job: None,
      shell_worker: None,
      shell_commands: [],
      holding_failure: False,
      event_hold: None,
      blocking: None,
      moved: None,
      agent: None,
      acp: False,
      ..,
    ) -> False
    _ -> True
  }
}

pub fn idle(state: State(m), expected: Checkpoint, kernel_used: Bool) -> Bool {
  case state.side_question {
    Some(side_question.Exchange(progress: side_question.Running(..), ..)) ->
      False
    _ ->
      settled(state, expected)
      && !pending(state)
      && !kernel_used
      && dict.size(state.held) == 0
  }
}
