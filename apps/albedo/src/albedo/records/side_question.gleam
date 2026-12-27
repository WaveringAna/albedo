//// Side-question exchange transitions; persistence lives in `conversation`.

import albedo/records/turn
import gleam/erlang/process
import gleam/json
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string

pub type Exchange {
  Exchange(
    id: String,
    question: String,
    asked_at: Int,
    dismissed: Bool,
    progress: Progress,
  )
}

pub type Progress {
  Running(worker: process.Pid, stop: turn.Latch)
  Answered(answer: String, checkpoint: Int, continuation: Continuation)
  Failed(reason: String)
  Cancelled
}

pub type Continuation {
  NotContinued
  Continuing(session_id: String)
  Continued(session_id: String)
}

pub type Promotion {
  Promotion(checkpoint: Int, question: String, answer: String)
}

pub type Refusal {
  Invalid
  Conflict
  Busy
  NoContext(detail: String)
  NotFound
  Unanswered
  ContinuingElsewhere
  ContinuedElsewhere(session_id: String)
  Unavailable
}

pub type Admission {
  Replayed(Exchange)
  Admitted
}

pub fn admit(
  current: Option(Exchange),
  id: String,
  question: String,
) -> Result(Admission, Refusal) {
  case current {
    Some(exchange) if exchange.id == id ->
      case exchange.question == question {
        True -> Ok(Replayed(exchange))
        False -> Error(Conflict)
      }
    _ ->
      case
        question == ""
        || string.code_unit_size(question) > 16_384
        || string.contains(question, "\u{0}")
      {
        True -> Error(Invalid)
        False ->
          case current {
            Some(Exchange(progress: Running(..), ..)) -> Error(Busy)
            _ -> Ok(Admitted)
          }
      }
  }
}

pub fn claim(
  current: Option(Exchange),
  id: String,
  session_id: String,
) -> Result(#(Exchange, Promotion), Refusal) {
  case current {
    Some(exchange) if exchange.id == id ->
      case exchange.progress {
        Answered(answer, checkpoint, continuation) -> {
          use next_continuation <- result.map(claim_continuation(
            continuation,
            session_id,
          ))
          #(
            Exchange(
              ..exchange,
              progress: Answered(answer, checkpoint, next_continuation),
            ),
            Promotion(checkpoint, exchange.question, answer),
          )
        }
        _ -> Error(Unanswered)
      }
    _ -> Error(NotFound)
  }
}

fn claim_continuation(
  continuation: Continuation,
  session_id: String,
) -> Result(Continuation, Refusal) {
  case continuation {
    NotContinued -> Ok(Continuing(session_id))
    Continuing(prior) if prior == session_id -> Ok(Continuing(session_id))
    Continued(prior) if prior == session_id -> Ok(continuation)
    Continuing(_) -> Error(ContinuingElsewhere)
    Continued(prior) -> Error(ContinuedElsewhere(prior))
  }
}

pub fn dismiss(
  current: Option(Exchange),
  id: String,
  dismissed: Bool,
) -> Result(Exchange, Refusal) {
  case current {
    Some(exchange) if exchange.id == id -> Ok(Exchange(..exchange, dismissed:))
    _ -> Error(NotFound)
  }
}

pub fn settle(
  exchange: Exchange,
  session_id: String,
  created: Bool,
) -> Exchange {
  case exchange.progress {
    Answered(answer, checkpoint, Continuing(prior)) if prior == session_id ->
      Exchange(
        ..exchange,
        progress: Answered(answer, checkpoint, case created {
          True -> Continued(session_id)
          False -> NotContinued
        }),
      )
    _ -> exchange
  }
}

pub fn encode(exchange: Exchange) -> json.Json {
  let #(status, answer, error, continuation) = case exchange.progress {
    Running(..) -> #("running", json.null(), json.null(), json.null())
    Cancelled -> #("cancelled", json.null(), json.null(), json.null())
    Failed(reason) -> #("failed", json.null(), json.string(reason), json.null())
    Answered(text, _, continued) -> #(
      "answered",
      json.string(text),
      json.null(),
      case continued {
        Continued(id) -> json.string(id)
        _ -> json.null()
      },
    )
  }
  json.object([
    #("id", json.string(exchange.id)),
    #("question", json.string(exchange.question)),
    #("asked_at", json.int(exchange.asked_at)),
    #("status", json.string(status)),
    #("answer", answer),
    #("error", error),
    #("continuation_session_id", continuation),
    #("dismissed", json.bool(exchange.dismissed)),
  ])
}
