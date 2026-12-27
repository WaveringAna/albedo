//// A session's side question, replayed against a model of its exchange.
////
//// Defects: an answer, a failure, or a tool-only reply that enters the
//// parent's history or runs a tool; a busy, conflicting, or replayed ask that
//// starts a second provider call or calls the provider with no context; a
//// cancel or dismissal lost or applied to the wrong exchange; a continuation
//// claimed by two targets, or settled for a target that did not claim it; an
//// exchange whose saved row disagrees with the live one, so a restart revives
//// a running ask, keeps a continuation whose session is gone, or loses a
//// dismissal. Ops run on the in-process harness, with a real store and actor
//// restart, which no pure test of `side_question` reaches. The generator uses
//// two ids, two questions, and two continuation targets (one an existing
//// session) so replays, conflicts, and rival claims happen.

import albedo/observation/session_activity
import albedo/records/history/conversation
import albedo/records/side_question as side
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/session_info
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

type Reply {
  Answer
  Fail
  ToolOnly
  Hold
}

type Op {
  Ask(id: Int, question: Int, reply: Reply)
  Cancel(id: Int)
  Dismiss(id: Int, dismissed: Bool)
  Claim(id: Int, target: Int)
  Settle(id: Int, target: Int, created: Bool)
  ParentTurn
  Restart
}

type Continuation {
  NotContinued
  Continuing(target: Int)
  Continued(target: Int)
}

type Status {
  Running
  Answered(answer: String, continuation: Continuation)
  Failed(restarted: Bool)
  Cancelled
}

type Exchange {
  Exchange(id: Int, question: Int, dismissed: Bool, status: Status)
}

type Model {
  Model(prepared: Bool, exchange: Option(Exchange), asks: Int, turns: Int)
}

/// Which outcome a call should have, by refusal kind.
type Outcome {
  Accepted
  Refused(side.Refusal)
}

fn on(id: Int) -> Generator(List(Op)) {
  let target = qcheck.bounded_int(0, 1)
  qcheck.from_generators(qcheck.return([Cancel(id)]), [
    qcheck.map(qcheck.bool(), fn(d) { [Dismiss(id, d)] }),
    qcheck.map(target, fn(t) { [Claim(id, t)] }),
    qcheck.map2(target, qcheck.bool(), fn(t, c) { [Settle(id, t, c)] }),
    // A creation settles the target it claimed for, or a rival does.
    qcheck.map3(target, target, qcheck.bool(), fn(claimed, settled, created) {
      [Claim(id, claimed), Settle(id, settled, created)]
    }),
  ])
}

/// An ask followed by what a client does with that exchange, or a stray
/// operation: a parent turn, a restart, or an op naming either id.
fn scene() -> Generator(List(Op)) {
  let id = qcheck.bounded_int(0, 1)
  let reply =
    qcheck.from_weighted_generators(#(4, qcheck.return(Answer)), [
      #(1, qcheck.return(Fail)),
      #(1, qcheck.return(ToolOnly)),
      #(3, qcheck.return(Hold)),
    ])
  qcheck.from_weighted_generators(
    #(6, {
      use #(i, q, r) <- qcheck.bind(qcheck.tuple3(
        id,
        qcheck.bounded_int(0, 1),
        reply,
      ))
      use follow <- qcheck.map(qcheck.generic_list(
        on(i),
        qcheck.bounded_int(0, 3),
      ))
      [Ask(i, q, r), ..list.flatten(follow)]
    }),
    [
      #(2, qcheck.bind(id, on)),
      #(1, qcheck.return([ParentTurn])),
      #(2, qcheck.return([Restart])),
    ],
  )
}

/// Every history starts with a turn: an unprepared ask has its own test.
fn ops() -> Generator(List(Op)) {
  qcheck.generic_list(scene(), qcheck.bounded_int(2, 6))
  |> qcheck.map(fn(scenes) { [ParentTurn, ..list.flatten(scenes)] })
}

fn id_text(id: Int) -> String {
  "019a0000-0000-7000-8000-00000000000" <> int.to_string(id)
}

fn question_text(question: Int) -> String {
  "side question " <> int.to_string(question)
}

fn answer_text(ask: Int) -> String {
  "side answer " <> int.to_string(ask)
}

/// Target 0 is a session that exists; target 1 was never created.
fn target_text(harness: h.Harness, target: Int) -> String {
  harness.id <> "-target-" <> int.to_string(target)
}

/// What the model expects from `op`, and its next state. Written from
/// robot-docs/sessions.md and the HTTP contract of side questions, not from
/// `side_question`.
fn step(model: Model, op: Op) -> #(Model, Outcome) {
  case op {
    Ask(id, question, reply) -> ask_exchange(model, id, question, reply)
    Cancel(id) -> cancel_exchange(model, id)
    Dismiss(id, dismissed) -> dismiss_exchange(model, id, dismissed)
    Claim(id, target) -> claim_step(model, id, target)
    Settle(id, target, created) -> settle_exchange(model, id, target, created)
    ParentTurn -> #(
      Model(..model, prepared: True, turns: model.turns + 1),
      Accepted,
    )
    Restart -> restart_exchange(model)
  }
}

fn ask_exchange(
  model: Model,
  id: Int,
  question: Int,
  reply: Reply,
) -> #(Model, Outcome) {
  case model.exchange {
    Some(current) if current.id == id ->
      case current.question == question {
        True -> #(model, Accepted)
        False -> #(model, Refused(side.Conflict))
      }
    _ if !model.prepared -> #(model, Refused(side.NoContext("")))
    Some(Exchange(status: Running, ..)) -> #(model, Refused(side.Busy))
    _ -> {
      let status = case reply {
        Answer -> Answered(answer_text(model.asks), NotContinued)
        Fail | ToolOnly -> Failed(False)
        Hold -> Running
      }
      #(
        Model(
          ..model,
          exchange: Some(Exchange(id, question, False, status)),
          asks: model.asks + 1,
        ),
        Accepted,
      )
    }
  }
}

fn cancel_exchange(model: Model, id: Int) -> #(Model, Outcome) {
  case model.exchange {
    Some(current) if current.id == id -> {
      let status = case current.status {
        Running -> Cancelled
        other -> other
      }
      #(Model(..model, exchange: Some(Exchange(..current, status:))), Accepted)
    }
    _ -> #(model, Refused(side.NotFound))
  }
}

fn dismiss_exchange(
  model: Model,
  id: Int,
  dismissed: Bool,
) -> #(Model, Outcome) {
  case model.exchange {
    Some(current) if current.id == id -> #(
      Model(..model, exchange: Some(Exchange(..current, dismissed:))),
      Accepted,
    )
    _ -> #(model, Refused(side.NotFound))
  }
}

fn claim_step(model: Model, id: Int, target: Int) -> #(Model, Outcome) {
  case model.exchange {
    Some(current) if current.id == id -> claim_exchange(model, current, target)
    _ -> #(model, Refused(side.NotFound))
  }
}

fn settle_exchange(
  model: Model,
  id: Int,
  target: Int,
  created: Bool,
) -> #(Model, Outcome) {
  case model.exchange {
    Some(current) if current.id == id ->
      case current.status {
        Answered(answer, Continuing(prior)) if prior == target -> {
          let continuation = case created {
            True -> Continued(target)
            False -> NotContinued
          }
          #(
            Model(
              ..model,
              exchange: Some(
                Exchange(..current, status: Answered(answer, continuation)),
              ),
            ),
            Accepted,
          )
        }
        _ -> #(model, Accepted)
      }
    _ -> #(model, Accepted)
  }
}

fn claim_exchange(
  model: Model,
  current: Exchange,
  target: Int,
) -> #(Model, Outcome) {
  case current.status {
    Answered(answer, NotContinued) -> #(
      Model(
        ..model,
        exchange: Some(
          Exchange(..current, status: Answered(answer, Continuing(target))),
        ),
      ),
      Accepted,
    )
    Answered(_, Continuing(prior)) if prior == target -> #(model, Accepted)
    Answered(_, Continued(prior)) if prior == target -> #(model, Accepted)
    Answered(_, Continuing(_)) -> #(model, Refused(side.ContinuingElsewhere))
    Answered(_, Continued(prior)) -> #(
      model,
      Refused(side.ContinuedElsewhere(int.to_string(prior))),
    )
    _ -> #(model, Refused(side.Unanswered))
  }
}

fn restart_exchange(model: Model) -> #(Model, Outcome) {
  let exchange =
    option.map(model.exchange, fn(current) {
      let status = case current.status {
        Running -> Failed(True)
        // A continuation survives only while its target session exists.
        Answered(answer, Continuing(0)) | Answered(answer, Continued(0)) ->
          Answered(answer, Continued(0))
        Answered(answer, _) -> Answered(answer, NotContinued)
        other -> other
      }
      Exchange(..current, status:)
    })
  #(Model(..model, exchange:), Accepted)
}

fn reply_for(reply: Reply, ask: Int, reached: process.Subject(Nil)) -> h.Reply {
  case reply {
    Answer -> h.text(answer_text(ask))
    Fail -> h.Reply([], h.Fails(types.InvalidRequest("fixture failure")))
    ToolOnly -> h.python("side-tool", "raise Exception('must not execute')")
    Hold -> h.Reply([], h.Hangs(reached))
  }
}

fn live(harness: h.Harness) -> Option(side.Exchange) {
  let assert Ok(captured) = session.capture(harness.session)
  captured.side_question
}

/// Wait until a started exchange is no longer running.
fn settled(harness: h.Harness, id: String, remaining: Int) -> Nil {
  let _ =
    poll.eventually(remaining, 20, fn() {
      case live(harness) {
        Some(side.Exchange(id: current, progress: side.Running(..), ..))
          if current == id
        -> False
        _ -> True
      }
    })
  Nil
}

fn outcome_of(result: Result(a, side.Refusal)) -> Outcome {
  case result {
    Ok(_) -> Accepted
    Error(reason) -> normal(Refused(reason))
  }
}

/// Compare refusals by kind: their details are prose.
fn normal(outcome: Outcome) -> Outcome {
  case outcome {
    Refused(side.NoContext(_)) -> Refused(side.NoContext(""))
    Refused(side.ContinuedElsewhere(_)) -> Refused(side.ContinuedElsewhere(""))
    other -> other
  }
}

fn run_op(
  harness: h.Harness,
  model: Model,
  op: Op,
) -> #(h.Harness, Outcome, Option(String)) {
  case op {
    Ask(id, question, reply) -> {
      let #(predicted, _) = step(model, op)
      let reached = process.new_subject()
      // Only an ask the model admits reaches the provider; a script reply
      // pushed for a refused one would answer the next parent turn instead.
      case predicted.asks > model.asks {
        True -> h.push(harness, [reply_for(reply, model.asks, reached)])
        False -> Nil
      }
      let result =
        session.ask_side_question(
          harness.session,
          id_text(id),
          question_text(question),
        )
      case predicted.asks > model.asks, reply {
        True, Hold -> {
          let assert Ok(Nil) = process.receive(reached, 20_000)
          Nil
        }
        True, _ -> settled(harness, id_text(id), 20_000)
        False, _ -> Nil
      }
      #(harness, outcome_of(result), None)
    }
    Cancel(id) -> #(
      harness,
      outcome_of(session.cancel_side_question(harness.session, id_text(id))),
      None,
    )
    Dismiss(id, dismissed) -> #(
      harness,
      outcome_of(session.dismiss_side_question(
        harness.session,
        id_text(id),
        dismissed,
      )),
      None,
    )
    Claim(id, target) -> {
      let result =
        session.claim_side_continuation(
          harness.session,
          id_text(id),
          target_text(harness, target),
        )
      let promoted = case result {
        Ok(promotion) -> Some(promotion.question <> "|" <> promotion.answer)
        Error(_) -> None
      }
      #(harness, outcome_of(result), promoted)
    }
    Settle(id, target, created) -> {
      session.settle_side_continuation(
        harness.session,
        id_text(id),
        target_text(harness, target),
        created,
      )
      #(harness, Accepted, None)
    }
    ParentTurn -> {
      h.push(harness, [h.text("parent answer " <> int.to_string(model.turns))])
      let _ = h.say(harness, "parent message " <> int.to_string(model.turns))
      h.idle(harness, 30_000)
      #(harness, Accepted, None)
    }
    Restart -> #(h.restart(harness), Accepted, None)
  }
}

fn describe(harness: h.Harness, exchange: Option(Exchange)) -> String {
  case exchange {
    None -> "none"
    Some(Exchange(id, question, dismissed, status)) ->
      id_text(id)
      <> " "
      <> question_text(question)
      <> " dismissed="
      <> string.inspect(dismissed)
      <> " "
      <> case status {
        Running -> "running"
        Cancelled -> "cancelled"
        Failed(True) -> "failed: restart"
        Failed(False) -> "failed"
        Answered(answer, continuation) ->
          "answered "
          <> answer
          <> " "
          <> case continuation {
            NotContinued -> "-"
            Continuing(t) -> "continuing " <> target_text(harness, t)
            Continued(t) -> "continued " <> target_text(harness, t)
          }
      }
  }
}

fn observed(exchange: Option(side.Exchange)) -> String {
  case exchange {
    None -> "none"
    Some(side.Exchange(id:, question:, dismissed:, progress:, ..)) ->
      id
      <> " "
      <> question
      <> " dismissed="
      <> string.inspect(dismissed)
      <> " "
      <> case progress {
        side.Running(..) -> "running"
        side.Cancelled -> "cancelled"
        side.Failed(reason) ->
          case string.contains(reason, "restart") {
            True -> "failed: restart"
            False -> "failed"
          }
        side.Answered(answer, _, continuation) ->
          "answered "
          <> answer
          <> " "
          <> case continuation {
            side.NotContinued -> "-"
            side.Continuing(t) -> "continuing " <> t
            side.Continued(t) -> "continued " <> t
          }
      }
  }
}

fn check(harness: h.Harness, model: Model, op: Op) -> Nil {
  let live = observed(live(harness))
  let expected = describe(harness, model.exchange)
  assert live == expected
    as { "after " <> string.inspect(op) <> ": " <> live <> " != " <> expected }
  // Nothing a side question said or ran reaches the parent's history.
  let history = string.inspect(list.map(h.transcript(harness), h.describe))
  assert !string.contains(history, "side question")
  assert !string.contains(history, "side answer")
  assert !string.contains(history, "must not execute")
}

/// Each provider request is either a parent turn's or a side question's,
/// and side questions are asked exactly as often as the model started one.
fn check_requests(harness: h.Harness, model: Model) -> Nil {
  let #(sides, parents) =
    list.partition(h.requests(harness), fn(request) {
      string.contains(string.inspect(request.input), "side question")
    })
  assert list.length(sides) == model.asks
  assert list.length(parents) == model.turns
}

pub fn a_side_question_follows_its_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use ops <- albedo_property.run(25, ops())
  let harness = h.start([], [])
  let assert Ok(_) =
    conversation.create(
      runtime.ledger(harness.host),
      session_info.Info(
        target_text(harness, 0),
        "continuation",
        harness.workspace,
        "scripted",
        "scripted-model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let #(harness, model) =
    list.fold(ops, #(harness, Model(False, None, 0, 0)), fn(state, op) {
      let #(harness, model) = state
      let #(next, expected) = step(model, op)
      let #(harness, outcome, promoted) = run_op(harness, model, op)
      assert outcome == normal(expected)
        as {
          "after "
          <> string.inspect(op)
          <> ": "
          <> string.inspect(outcome)
          <> " != "
          <> string.inspect(expected)
        }
      // A claim promotes the exchange's own question and answer.
      case promoted, model.exchange {
        Some(text), Some(Exchange(question:, status: Answered(answer, _), ..))
        -> {
          assert text == question_text(question) <> "|" <> answer
        }
        _, _ -> Nil
      }
      check(harness, next, op)
      #(harness, next)
    })
  check_requests(harness, model)
  h.stop(harness)
}

/// A side question asked while the parent's turn waits on the provider is
/// answered beside it from the same request prefix, and the parent keeps
/// running.
pub fn an_answer_beside_a_turn_shares_its_prefix_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let reached = process.new_subject()
  let held = h.Reply([], h.Waits(reached, h.text_turn("parent answer")))
  let harness = h.start([h.text("first"), held, h.text("side answer")], [])
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let _ = h.say(harness, "hold parent")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(_) =
    session.ask_side_question(harness.session, id_text(0), question_text(0))
  settled(harness, id_text(0), 20_000)
  let assert Some(side.Exchange(
    progress: side.Answered("side answer", _, _),
    ..,
  )) = live(harness)
  assert h.session_summary(harness).status.phase != session_activity.Idle
  let assert [_, parent, side_request] =
    list.filter(h.requests(harness), fn(request) { !h.is_title(request) })
  assert parent.instructions == side_request.instructions
  assert parent.tools == side_request.tools
  assert list.take(side_request.input, list.length(parent.input))
    == parent.input
  assert list.length(side_request.input) == list.length(parent.input) + 1
  process.send(release, Nil)
  h.idle(harness, 30_000)
  h.stop(harness)
}

/// An ask before any turn has no context and never calls the provider.
pub fn an_unprepared_session_does_not_call_the_provider_test() -> Nil {
  let harness = h.start([], [])
  let assert Error(side.NoContext(_)) =
    session.ask_side_question(harness.session, id_text(0), question_text(0))
  assert h.requests(harness) == []
  h.stop(harness)
}

/// While an ask runs, the same id and question replays it, another question
/// under that id conflicts, and another id is busy. A cancel ends it as
/// cancelled, and a new ask is admitted afterwards.
pub fn replay_conflict_busy_and_cancel_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start(
      [h.text("first"), h.Reply([], h.Hangs(reached)), h.text("next")],
      [],
    )
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let ask = fn(id, question) {
    session.ask_side_question(
      harness.session,
      id_text(id),
      question_text(question),
    )
  }
  let assert Ok(first) = ask(0, 0)
  let assert Ok(Nil) = process.receive(reached, 20_000)
  let assert Ok(replayed) = ask(0, 0)
  assert replayed.id == first.id && replayed.asked_at == first.asked_at
  assert ask(0, 1) == Error(side.Conflict)
  assert ask(1, 0) == Error(side.Busy)
  let assert Ok(side.Exchange(progress: side.Cancelled, ..)) =
    session.cancel_side_question(harness.session, id_text(0))
  let assert Some(side.Exchange(progress: side.Cancelled, ..)) = live(harness)
  let assert Ok(_) = ask(1, 0)
  settled(harness, id_text(1), 20_000)
  let assert Some(side.Exchange(progress: side.Answered("next", _, _), ..)) =
    live(harness)
  h.stop(harness)
}

/// A restart fails an ask that was running, naming the restart.
pub fn a_restart_fails_a_running_side_question_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness = h.start([h.text("first"), h.Reply([], h.Hangs(reached))], [])
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let assert Ok(_) =
    session.ask_side_question(harness.session, id_text(0), question_text(0))
  let assert Ok(Nil) = process.receive(reached, 20_000)
  let harness = h.restart(harness)
  let assert Some(side.Exchange(progress: side.Failed(reason), ..)) =
    live(harness)
  assert string.contains(reason, "restart")
  h.stop(harness)
}

/// A rewind to before the exchange's checkpoint removes it with the history
/// it was asked about.
pub fn a_rewind_before_its_checkpoint_removes_the_exchange_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([h.text("first"), h.text("side answer")], [])
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let assert Ok(_) =
    session.ask_side_question(harness.session, id_text(0), question_text(0))
  settled(harness, id_text(0), 20_000)
  // The first user message is the first transcript row.
  let assert Ok(_) = session.rewind(harness.session, h.uuid_v7(), 1, None)
  let harness = h.reopen(harness)
  assert live(harness) == None
  h.stop(harness)
}
