//// Actor handlers for session side questions (ask, cancel, dismiss,
//// continuation claim/settle, and worker completion).

import albedo/observation/events as view
import albedo/records/side_question
import albedo/records/turn
import albedo/runtime
import albedo/session/session_state.{type State}
import albedo/session/turns/session_kernel_boot.{type BootMessages}
import albedo/session/turns/session_shared
import albedo/session/turns/session_side_question
import albedo/session/work/session_run
import albedo_clock
import albedo_sdk/history as stored_history
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process.{type Subject}
import gleam/option.{None, Some}
import gleam/otp/actor

fn publish_side(
  state: State(message),
  exchange: side_question.Exchange,
) -> State(message) {
  use <- bool.guard(when: state.side_question == Some(exchange), return: state)
  let _saved =
    session_side_question.save(
      runtime.ledger(state.host),
      state.info.id,
      exchange,
    )
  session_state.emit(
    session_state.State(..state, side_question: Some(exchange)),
    view.SideQuestion(exchange),
  )
}

@internal
pub fn cancel_side_worker(state: State(message)) -> Nil {
  case state.side_question {
    Some(side_question.Exchange(
      progress: side_question.Running(worker, stop),
      ..,
    )) -> turn.cancel_call(worker, stop)
    _ -> Nil
  }
}

@internal
pub fn finish_side(
  state: State(message),
  id: String,
  outcome: session_run.Supervised(session_side_question.Answer),
) -> actor.Next(State(message), message) {
  let state = session_shared.synced_spend(state)
  case state.side_question {
    Some(exchange) if exchange.id == id ->
      case exchange.progress {
        side_question.Running(..) -> {
          let progress = case outcome {
            session_run.Done(Ok(answer)) ->
              side_question.Answered(
                answer.text,
                answer.checkpoint,
                side_question.NotContinued,
              )
            session_run.Done(Error(reason)) -> side_question.Failed(reason)
            session_run.Stopped ->
              side_question.Failed("side question cancelled or timed out")
          }
          actor.continue(publish_side(
            state,
            side_question.Exchange(..exchange, progress:),
          ))
        }
        _ -> actor.continue(state)
      }
    _ -> actor.continue(state)
  }
}

@internal
pub fn ask_side(
  state: State(message),
  id: String,
  question: String,
  reply: Subject(Result(side_question.Exchange, side_question.Refusal)),
  ask_work: message,
  on_finished: fn(session_run.Supervised(session_side_question.Answer)) ->
    message,
  boot: BootMessages(message),
) -> actor.Next(State(message), message) {
  use <- bool.lazy_guard(state.closing || state.moved != None, fn() {
    session_shared.answer(
      state,
      reply,
      Error(side_question.NoContext("send a message first in an open session")),
    )
  })
  case side_question.admit(state.side_question, id, question) {
    Error(reason) -> session_shared.answer(state, reply, Error(reason))
    Ok(side_question.Replayed(exchange)) ->
      session_shared.answer(state, reply, Ok(exchange))
    Ok(side_question.Admitted) ->
      case session_state.composition(state) {
        None ->
          case
            stored_history.snapshot(
              storage.host(runtime.ledger(state.host)),
              state.info.id,
            )
          {
            Ok(transcript.Snapshot(upper: upper, ..)) if upper > 0 ->
              case
                option.is_none(state.booting)
                && !session_shared.uses_kernel_transition(state)
              {
                True ->
                  actor.continue(session_kernel_boot.request_composition(
                    state,
                    ask_work,
                    boot,
                  ))
                False ->
                  actor.continue(session_kernel_boot.park(state, ask_work, boot))
              }
            _ ->
              session_shared.answer(
                state,
                reply,
                Error(side_question.NoContext(
                  "send a message first to prepare conversation context",
                )),
              )
          }
        Some(prepared) -> {
          let capture =
            session_side_question.Capture(
              state.host,
              state.home,
              state.info,
              prepared,
              state.pin,
            )
          let #(worker, stop) =
            session_side_question.start(
              capture,
              question,
              state.self,
              on_finished,
            )
          let exchange =
            side_question.Exchange(
              id,
              question,
              albedo_clock.system_ms(),
              False,
              side_question.Running(worker, stop),
            )
          session_shared.answer(
            publish_side(state, exchange),
            reply,
            Ok(exchange),
          )
        }
      }
  }
}

@internal
pub fn handle_cancel_side_question(
  state: State(message),
  id: String,
  reply: Subject(Result(side_question.Exchange, side_question.Refusal)),
) -> actor.Next(State(message), message) {
  case state.side_question {
    Some(exchange) if exchange.id == id -> {
      let exchange = case exchange.progress {
        side_question.Running(worker, stop) -> {
          turn.cancel_call(worker, stop)
          side_question.Exchange(..exchange, progress: side_question.Cancelled)
        }
        _ -> exchange
      }
      session_shared.answer(publish_side(state, exchange), reply, Ok(exchange))
    }
    _ -> session_shared.answer(state, reply, Error(side_question.NotFound))
  }
}

@internal
pub fn handle_dismiss_side_question(
  state: State(message),
  id: String,
  dismissed: Bool,
  reply: Subject(Result(side_question.Exchange, side_question.Refusal)),
) -> actor.Next(State(message), message) {
  case side_question.dismiss(state.side_question, id, dismissed) {
    Error(reason) -> session_shared.answer(state, reply, Error(reason))
    Ok(exchange) ->
      session_shared.answer(publish_side(state, exchange), reply, Ok(exchange))
  }
}

@internal
pub fn handle_claim_side_continuation(
  state: State(message),
  id: String,
  target: String,
  reply: Subject(Result(side_question.Promotion, side_question.Refusal)),
) -> actor.Next(State(message), message) {
  case side_question.claim(state.side_question, id, target) {
    Error(reason) -> session_shared.answer(state, reply, Error(reason))
    Ok(#(exchange, promotion)) -> {
      let _saved =
        session_side_question.save(
          runtime.ledger(state.host),
          state.info.id,
          exchange,
        )
      session_shared.answer(
        session_state.State(..state, side_question: Some(exchange)),
        reply,
        Ok(promotion),
      )
    }
  }
}

@internal
pub fn handle_settle_side_continuation(
  state: State(message),
  id: String,
  target: String,
  created: Bool,
) -> actor.Next(State(message), message) {
  case state.side_question {
    Some(exchange) if exchange.id == id ->
      actor.continue(publish_side(
        state,
        side_question.settle(exchange, target, created),
      ))
    _ -> actor.continue(state)
  }
}
