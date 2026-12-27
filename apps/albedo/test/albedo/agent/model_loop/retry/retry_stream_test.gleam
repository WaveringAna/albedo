//// The provider retry ladder (`retry.retry_stream`).
////
//// Defects: retrying an error that should end the call, retrying a call the
//// provider accepted and then went silent on more than once in a step
//// (including after a salvaged attempt), the wrong number of attempts, waits
//// that do not double from 250 ms, sleeping or retrying after the run was
//// cancelled, losing salvaged output, and keeping the first answer that looped
//// or dropping a later one. Each needs a provider that fails in
//// a chosen order. The end-to-end versions waited out real socket timeouts
//// and backoff; here the provider, the publisher, and the sleep are scripted
//// and every call is recorded, so the whole trace is compared with a model
//// written from the ladder's documentation: eight attempts, waits doubling
//// from 250 ms, one more go for an accepted timeout, a salvaged attempt
//// resuming instead of retrying, and a first loop leaving only a note.

import albedo/agent/model_loop/faults.{type Faults, Faults}
import albedo/agent/model_loop/loop/retry.{Answered, Resumed}
import albedo/observation/events as view
import albedo_model as types
import albedo_property
import albedo_sdk/transcript
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import qcheck.{type Generator}

/// What one scripted attempt does.
type Step {
  Succeeds
  Fails(error: types.Error, salvage: Salvage)
}

/// What salvaging a failed attempt's output yields.
type Salvage {
  Nothing
  Kept
  SalvageFails
}

/// Every effect `retry_stream` has, in order.
type Effect {
  Ran(attempt: Int)
  Salvaged(note_only: Bool)
  Published(attempt: Int, delay: Int)
  Reset(attempt: Int)
  Slept(error: types.Error, delay: Int)
}

type Outcome {
  AnsweredAt(attempt: Int)
  ResumedAt(next: Int, faults: Faults)
  Failed(types.Error)
}

const kept = [
  transcript.Entry(
    types.User("kept"),
    Some(7),
    None,
    None,
    Some(transcript.SourceRef("s", 1)),
    None,
    True,
  ),
]

fn error() -> Generator(types.Error) {
  qcheck.from_generators(qcheck.return(types.ConnectionError("reset")), [
    qcheck.return(types.Timeout(types.Connecting, 1000)),
    qcheck.return(types.Timeout(types.AwaitingHeaders, 1000)),
    qcheck.return(types.Timeout(types.AwaitingFirstEvent, 1000)),
    qcheck.return(types.Timeout(types.Streaming, 1000)),
    qcheck.return(types.UnexpectedEnd),
    qcheck.return(types.Looped),
    qcheck.return(types.Refused(types.Unavailable, Some(503), "busy")),
    qcheck.return(types.Refused(types.ContextTooLong, None, "too long")),
    qcheck.return(types.InvalidRequest("bad")),
    qcheck.return(types.Cancelled),
  ])
}

fn step() -> Generator(Step) {
  let salvage =
    qcheck.from_weighted_generators(#(6, qcheck.return(Nothing)), [
      #(1, qcheck.return(Kept)),
      #(1, qcheck.return(SalvageFails)),
    ])
  qcheck.from_weighted_generators(#(1, qcheck.return(Succeeds)), [
    #(5, qcheck.map2(error(), salvage, Fails)),
  ])
}

type Case {
  Case(
    script: List(Step),
    first: Int,
    faults: Faults,
    /// The retry notice for this attempt finds the run cancelled.
    cancel_at: Int,
  )
}

fn case_() -> Generator(Case) {
  qcheck.map4(
    qcheck.generic_list(step(), qcheck.bounded_int(0, 10)),
    qcheck.bounded_int(1, 3),
    qcheck.map3(qcheck.bounded_int(0, 1), qcheck.bool(), qcheck.bool(), Faults),
    qcheck.bounded_int(1, 14),
    Case,
  )
}

/// The documented waits before attempts 2 through 8.
const waits = [250, 500, 1000, 2000, 4000, 8000, 16_000]

fn at(items: List(a), index: Int) -> Result(a, Nil) {
  list.drop(items, index) |> list.first
}

fn transient(error: types.Error) -> Bool {
  case error {
    types.ConnectionError(_)
    | types.Timeout(..)
    | types.UnexpectedEnd
    | types.Looped
    | types.Refused(types.Unavailable, ..) -> True
    _ -> False
  }
}

/// The provider accepted the request and then went silent.
fn accepted(error: types.Error) -> Bool {
  case error {
    types.Timeout(types.AwaitingFirstEvent, _)
    | types.Timeout(types.Streaming, _) -> True
    _ -> False
  }
}

/// The step's faults after `error`, and whether the answer it ended is dropped.
fn faulted(faults: Faults, error: types.Error) -> #(Faults, Bool) {
  let looped = error == types.Looped
  let silent = case accepted(error) {
    True -> faults.accepted_timeouts + 1
    False -> faults.accepted_timeouts
  }
  #(
    Faults(silent, faults.looped || looped, faults.nudged),
    looped && !faults.looped,
  )
}

/// The model of the ladder: the effects in order and the outcome.
fn model(case_: Case) -> #(List(Effect), Outcome) {
  model_loop(case_, case_.first, case_.faults, [])
}

fn model_loop(
  case_: Case,
  attempt: Int,
  faults: Faults,
  effects: List(Effect),
) -> #(List(Effect), Outcome) {
  let effects = [Ran(attempt), ..effects]
  case at(case_.script, attempt - case_.first) {
    Error(Nil) | Ok(Succeeds) -> #(list.reverse(effects), AnsweredAt(attempt))
    Ok(Fails(error, salvage)) -> {
      let #(faults, dropped) = faulted(faults, error)
      case attempt < 8 && transient(error) && faults.accepted_timeouts <= 1 {
        False -> #(list.reverse(effects), Failed(error))
        True -> {
          let assert Ok(delay) = at(waits, attempt - 1)
          let effects = [Salvaged(dropped), ..effects]
          let effects = [Published(attempt + 1, delay), ..effects]
          case case_.cancel_at == attempt + 1 {
            True -> #(list.reverse(effects), Failed(types.Cancelled))
            False -> {
              let effects = [Slept(error, delay), Reset(attempt), ..effects]
              case salvage {
                Kept -> #(list.reverse(effects), ResumedAt(attempt + 1, faults))
                _ -> model_loop(case_, attempt + 1, faults, effects)
              }
            }
          }
        }
      }
    }
  }
}

fn run(case_: Case) -> #(List(Effect), Outcome) {
  let effects = process.new_subject()
  let record = fn(effect) { process.send(effects, effect) }
  // The attempts that failed, for `salvage` to read the last of.
  let failed = process.new_subject()
  let result =
    retry.retry_stream(
      fn(attempt) {
        record(Ran(attempt))
        process.send(failed, attempt)
        case at(case_.script, attempt - case_.first) {
          Error(Nil) | Ok(Succeeds) -> Ok(attempt)
          Ok(Fails(error, _)) -> Error(error)
        }
      },
      fn(event) {
        case event {
          view.Retry(run_id: "run", attempt:, delay_ms:, ..) -> {
            record(Published(attempt, delay_ms))
            case_.cancel_at != attempt
          }
          _ -> panic as "retry_stream published something besides a retry"
        }
      },
      "run",
      fn(attempt) { record(Reset(attempt)) },
      fn(recovery) {
        record(
          Salvaged(case recovery {
            retry.NoteOnly(_) -> True
            retry.KeepOutput(_) -> False
          }),
        )
        let assert Ok(attempt) = list.last(drain(failed, []))
        let assert Ok(Fails(_, salvage)) =
          at(case_.script, attempt - case_.first)
        case salvage {
          Nothing -> Ok([])
          Kept -> Ok(kept)
          SalvageFails -> Error("disk full")
        }
      },
      fn(error, delay) { record(Slept(error, delay)) },
      case_.first,
      case_.faults,
    )
  let outcome = observed_outcome(result)
  #(drain(effects, []), outcome)
}

fn drain(effects: Subject(a), acc: List(a)) -> List(a) {
  case process.receive(effects, 0) {
    Ok(effect) -> drain(effects, [effect, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

pub fn the_retry_ladder_follows_its_documented_policy_test() -> Nil {
  use case_ <- albedo_property.run(500, case_())
  assert run(case_) == model(case_)
}

/// A provider that never answers gets the whole ladder: eight attempts and
/// seven doubling waits, about 32 s.
pub fn a_provider_that_never_answers_gets_eight_attempts_test() -> Nil {
  let silent = Fails(types.Timeout(types.AwaitingHeaders, 1000), Nothing)
  let #(effects, outcome) = run(Case(list.repeat(silent, 9), 1, faults.none, 0))
  assert outcome == Failed(types.Timeout(types.AwaitingHeaders, 1000))
  assert list.count(effects, is_ran) == 8
  let slept =
    list.filter_map(effects, fn(effect) {
      case effect {
        Slept(_, delay) -> Ok(delay)
        _ -> Error(Nil)
      }
    })
  assert slept == waits
}

fn is_ran(effect: Effect) -> Bool {
  case effect {
    Ran(_) -> True
    _ -> False
  }
}

/// A call the provider accepted and then went silent on is sent once more,
/// and a salvaged broken stream in between keeps that budget spent.
pub fn a_silent_accepted_call_is_retried_once_across_a_salvage_test() -> Nil {
  let silent = Fails(types.Timeout(types.AwaitingFirstEvent, 1000), Nothing)
  let broken = Fails(types.UnexpectedEnd, Kept)
  let timed_out = Faults(..faults.none, accepted_timeouts: 1)
  let #(_, outcome) = run(Case([silent, broken], 1, faults.none, 0))
  assert outcome == ResumedAt(3, timed_out)
  // The resumed call starts with that budget spent.
  let #(effects, outcome) = run(Case([silent], 3, timed_out, 0))
  assert outcome == Failed(types.Timeout(types.AwaitingFirstEvent, 1000))
  assert effects == [Ran(3)]
}

/// Both attempts leave notes. Only the second leaves its output too.
pub fn the_first_loop_is_dropped_and_the_second_is_kept_test() -> Nil {
  let loops = Fails(types.Looped, Kept)
  let looped = Faults(..faults.none, looped: True)
  let #(effects, outcome) = run(Case([loops], 1, faults.none, 0))
  assert outcome == ResumedAt(2, looped)
  assert effects
    == [
      Ran(1),
      Salvaged(True),
      Published(2, 250),
      Reset(1),
      Slept(types.Looped, 250),
    ]
  let #(effects, outcome) = run(Case([loops], 2, looped, 0))
  assert outcome == ResumedAt(3, looped)
  assert effects
    == [
      Ran(2),
      Salvaged(False),
      Published(3, 500),
      Reset(2),
      Slept(types.Looped, 500),
    ]
}

fn observed_outcome(
  result: Result(retry.Attempt(Int), types.Error),
) -> Outcome {
  case result {
    Ok(Answered(attempt)) -> AnsweredAt(attempt)
    Ok(Resumed(kept: k, next:, faults:)) if k == kept -> ResumedAt(next, faults)
    Ok(Resumed(..)) -> panic as "resumed without the salvaged output"
    Ok(retry.Restarted) ->
      panic as "provider retries do not restart for steering"
    Error(error) -> Failed(error)
  }
}
