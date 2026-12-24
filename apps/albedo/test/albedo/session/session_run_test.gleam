//// The worker's calls to its session actor, and provider-helper cleanup.
////
//// Defects: a publish that stops streaming on a merely slow owner, or keeps
//// a tool gate open once cancelled; progress that continues past a stall,
//// a cancel, or a dead owner, or is sent once cancelled; a commit or drain
//// retried after a stall (it may already be saved), or that hangs or claims
//// success when the owner stops after acknowledging; a provider helper left
//// running after the owner dies or the run is cancelled. Acknowledgment races
//// and monitors are only reachable in process.

import albedo/storage/core_store
import albedo_sdk/session_info

import albedo/history/conversation
import albedo/observation/events
import albedo/session/session_run
import albedo/session/turn
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleeunit/should
import qcheck

fn server(mode: fn(message) -> actor.Next(Nil, message)) -> Subject(message) {
  let assert Ok(started) =
    actor.new(Nil)
    |> actor.on_message(fn(_, message) { mode(message) })
    |> actor.start
  started.data
}

/// A stand-in for the session actor's protocol.
type Owner {
  Publish(reply: Subject(Bool))
  Progress(reply: Subject(Bool))
  Commit(
    answer: Subject(Result(List(transcript.Entry), String)),
    ack: Subject(Nil),
  )
  Drain(answer: Subject(Result(turn.Joined, String)), ack: Subject(Nil))
  Commits(reply: Subject(Int))
  Unused
}

fn messages() -> session_run.Messages(Owner) {
  session_run.Messages(
    publish: fn(_, _, reply) { Publish(reply) },
    tool_progress_delta: fn(_, _, _, _, _, _, reply) { Progress(reply) },
    tool_progress_running: fn(_, _, _, _, _, _, reply) { Progress(reply) },
    tool_progress_reset: unused_three,
    tool_progress_finish: unused_three,
    commit: fn(_, _, _, _, _, _, answer, ack) { Commit(answer, ack) },
    salvage: fn(_, _, _, _) { Unused },
    context: fn(_, _, _, _) { Unused },
    drain: fn(_, _, answer, ack) { Drain(answer, ack) },
    pin: unused_three,
    prefix: unused_three,
    sent: unused_three,
    shell_delivery: unused_three,
    compacting: unused_three,
    finished: unused_two,
    collect: Unused,
    acquire: unused_two,
    boundary: unused_two,
  )
}

fn ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  ledger
}

/// Cancels a run whose worker is `pid`, which the cancel wakes.
fn cancel_worker(stop: turn.Latch, pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  let _ =
    turn.cancel(
      turn.Running(turn.new_run("run", pid, monitor, stop, turn.Turn(None))),
      [],
    )
  process.demonitor_process(monitor)
}

/// One call the worker makes.
type Call {
  CallPublish
  CallProgress
  CallRunning
  CallCommit
  CallDrain
}

/// How the owner treats the message a call sends.
type Behaviour {
  Answer(keep_going: Bool)
  /// Never answers.
  Stall
  /// Stops without answering.
  Die
  /// Acknowledges a commit or drain, then stops before answering.
  AckThenStop
  /// Acknowledges a commit or drain and answers later, as a slow store does.
  AckLate
  /// Raises the run's stop latch, then answers to go on.
  RaiseThenAnswer
  /// Not scripted: a message the model said would not be sent.
  Unexpected
}

type Step {
  /// The run is cancelled.
  Raise
  Send(call: Call, behaviour: Behaviour)
}

type Outcome {
  Kept(Bool)
  Committed(Result(Nil, String))
}

fn call_label(call: Call) -> String {
  case call {
    CallDrain -> "steering "
    _ -> "commit "
  }
}

/// What the worker sees, written from session_run's documented policy:
/// publish tolerates a stall until cancelled; progress refuses on a stall,
/// a cancel, or a missing owner, and sends nothing once cancelled; a commit
/// or drain is sent once and fails on a stall or a stopped owner.
fn expect(
  call: Call,
  behaviour: Behaviour,
  alive: Bool,
  raised: Bool,
) -> #(Outcome, Bool, Bool, Bool) {
  // #(outcome, message sent, owner alive after, raised after)
  case call, alive {
    CallPublish, False | CallProgress, False | CallRunning, False -> #(
      Kept(False),
      False,
      False,
      raised,
    )
    CallCommit, False | CallDrain, False -> #(
      Committed(Error(call_label(call) <> "unconfirmed: the session stopped")),
      False,
      False,
      raised,
    )
    CallPublish, True -> expect_publish(behaviour, raised)
    CallProgress, True | CallRunning, True -> expect_progress(behaviour, raised)
    CallCommit, True | CallDrain, True -> expect_commit(call, behaviour, raised)
  }
}

fn expect_publish(
  behaviour: Behaviour,
  raised: Bool,
) -> #(Outcome, Bool, Bool, Bool) {
  case behaviour {
    Answer(keep) -> #(Kept(keep), True, True, raised)
    Stall -> #(Kept(!raised), True, True, raised)
    Die | AckThenStop -> #(Kept(False), True, False, raised)
    AckLate -> #(Kept(True), True, True, raised)
    RaiseThenAnswer -> #(Kept(True), True, True, True)
    Unexpected -> panic as "never generated"
  }
}

fn expect_progress(
  behaviour: Behaviour,
  raised: Bool,
) -> #(Outcome, Bool, Bool, Bool) {
  case raised, behaviour {
    True, _ -> #(Kept(False), False, True, True)
    False, Answer(keep) -> #(Kept(keep), True, True, False)
    False, Stall -> #(Kept(False), True, True, False)
    False, Die | False, AckThenStop -> #(Kept(False), True, False, False)
    False, AckLate -> #(Kept(True), True, True, False)
    False, RaiseThenAnswer -> #(Kept(False), True, True, True)
    False, Unexpected -> panic as "never generated"
  }
}

fn expect_commit(
  call: Call,
  behaviour: Behaviour,
  raised: Bool,
) -> #(Outcome, Bool, Bool, Bool) {
  let what = call_label(call)
  let stopped = what <> "unconfirmed: the session stopped"
  let stalled =
    what <> "unconfirmed after a session stall; it may still be saved"
  case behaviour {
    Answer(_) | AckLate -> #(Committed(Ok(Nil)), True, True, raised)
    RaiseThenAnswer -> #(Committed(Ok(Nil)), True, True, True)
    Stall -> #(Committed(Error(stalled)), True, True, raised)
    Die | AckThenStop -> #(Committed(Error(stopped)), True, False, raised)
    Unexpected -> panic as "never generated"
  }
}

type Scripted {
  Scripted(behaviours: List(Behaviour), received: Int)
}

/// The owner: each protocol message takes the next scripted behaviour.
fn scripted_owner(
  behaviours: List(Behaviour),
  stop: turn.Latch,
  worker: process.Pid,
) -> Subject(Owner) {
  let assert Ok(started) =
    actor.new(Scripted(behaviours, 0))
    |> actor.on_message(fn(state, message) {
      case message {
        Commits(reply) -> {
          process.send(reply, state.received)
          actor.continue(state)
        }
        Unused -> actor.continue(state)
        _ -> {
          // A message the model did not expect finds the script empty and
          // is refused, so the call's outcome or the final count fails.
          let #(behaviour, rest) = case state.behaviours {
            [behaviour, ..rest] -> #(behaviour, rest)
            [] -> #(Unexpected, [])
          }
          let state = Scripted(rest, state.received + 1)
          let acknowledges = case message {
            Commit(..) | Drain(..) -> True
            _ -> False
          }
          case behaviour {
            Stall -> actor.continue(state)
            Die -> actor.stop()
            AckThenStop if !acknowledges -> actor.stop()
            _ -> reply_to_worker(state, message, behaviour, stop, worker)
          }
        }
      }
    })
    |> actor.start
  started.data
}

fn reply_to_worker(
  state: Scripted,
  message: Owner,
  behaviour: Behaviour,
  stop: turn.Latch,
  worker: process.Pid,
) -> actor.Next(Scripted, Owner) {
  case behaviour {
    RaiseThenAnswer -> cancel_worker(stop, worker)
    _ -> Nil
  }
  let keep = case behaviour {
    Answer(keep) -> keep
    Unexpected -> False
    _ -> True
  }
  case message, behaviour {
    Publish(reply), _ | Progress(reply), _ -> {
      process.send(reply, keep)
      actor.continue(state)
    }
    Commit(_, ack), AckThenStop | Drain(_, ack), AckThenStop -> {
      process.send(ack, Nil)
      actor.stop()
    }
    _, _ -> answer_request(state, message, behaviour)
  }
}

fn answer_request(
  state: Scripted,
  message: Owner,
  behaviour: Behaviour,
) -> actor.Next(Scripted, Owner) {
  case message, behaviour {
    Commit(answer, ack), AckLate -> {
      process.send(ack, Nil)
      process.spawn(fn() {
        // nolint: albedo_test_sleep -- Simulated delayed Commit reply in AckLate stub actor.
        process.sleep(20)
        process.send(answer, Ok([]))
      })
      actor.continue(state)
    }
    Drain(answer, ack), AckLate -> {
      process.send(ack, Nil)
      process.spawn(fn() {
        // nolint: albedo_test_sleep -- Simulated delayed Drain reply in AckLate stub actor.
        process.sleep(20)
        process.send(answer, Ok(#(7, [])))
      })
      actor.continue(state)
    }
    Commit(answer, ack), Unexpected -> {
      process.send(ack, Nil)
      process.send(answer, Error("unexpected"))
      actor.continue(state)
    }
    Drain(answer, ack), Unexpected -> {
      process.send(ack, Nil)
      process.send(answer, Error("unexpected"))
      actor.continue(state)
    }
    Commit(answer, ack), _ -> {
      process.send(ack, Nil)
      process.send(answer, Ok([]))
      actor.continue(state)
    }
    Drain(answer, ack), _ -> {
      process.send(ack, Nil)
      process.send(answer, Ok(#(7, [])))
      actor.continue(state)
    }
    _, _ -> actor.continue(state)
  }
}

fn call(
  owner: Subject(Owner),
  ledger: store.Store,
  stop: turn.Latch,
  call: Call,
  behaviour: Behaviour,
) -> Outcome {
  // A stall costs the whole wait, so only a stalling owner gets a short one.
  let waiting = case behaviour {
    Stall -> 30
    _ -> 10_000
  }
  let ok = fn(result: Result(a, String)) {
    Committed(result.replace(result, Nil))
  }
  case call {
    CallPublish ->
      Kept(session_run.publish_fn(owner, "run", messages(), stop, waiting:)(
        events.Checkpoint,
      ))
    CallProgress ->
      Kept(session_run.tool_progress_delta_fn(
        owner,
        "run",
        messages(),
        stop,
        waiting:,
      )(0, 1, 0, "python", "fragment"))
    CallRunning ->
      Kept(session_run.tool_progress_running_fn(
        owner,
        "run",
        messages(),
        stop,
        waiting:,
      )(0, 1, 0, "tool", "python"))
    CallCommit ->
      ok(session_run.commit_fn(owner, ledger, "run", messages(), waiting:)(
        [],
        session_info.Tool,
        None,
        None,
        conversation.no_follow,
      ))
    CallDrain ->
      ok(session_run.drain_fn(owner, ledger, "run", messages(), waiting:)(True))
  }
}

/// One to ten steps, every call meeting every behaviour
/// (`albedo_property.sequence`).
fn steps() -> qcheck.Generator(List(Step)) {
  let call =
    qcheck.from_weighted_generators(#(3, qcheck.return(CallPublish)), [
      #(2, qcheck.return(CallProgress)),
      #(2, qcheck.return(CallRunning)),
      #(2, qcheck.return(CallCommit)),
      #(2, qcheck.return(CallDrain)),
    ])
  let behaviour =
    qcheck.from_generators(qcheck.return(Answer(True)), [
      qcheck.return(Answer(False)),
      qcheck.return(Stall),
      qcheck.return(Die),
      qcheck.return(AckThenStop),
      qcheck.return(AckLate),
      qcheck.return(RaiseThenAnswer),
    ])
  albedo_property.sequence(
    [#(1, qcheck.return(Raise)), #(11, qcheck.map2(call, behaviour, Send))],
    1,
    10,
  )
}

/// Each call's outcome follows the documented policy, and the owner
/// receives exactly the messages the policy sends: none is retried, and a
/// cancelled run sends no progress.
pub fn worker_calls_follow_the_owner_protocol_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use steps <- albedo_property.run(150, steps())
  let stop = turn.latch()
  let ledger = ledger()
  // The owner pops one behaviour per message it receives; the model says
  // which calls send one.
  let #(_, _, sent, script) = expected_script(steps)
  let owner = scripted_owner(list.reverse(script), stop, process.self())
  let #(alive, _) =
    list.fold(steps, #(True, False), fn(state, step) {
      let #(alive, raised) = state
      case step {
        Raise -> {
          cancel_worker(stop, process.self())
          #(alive, True)
        }
        Send(c, behaviour) -> {
          let #(want, _, alive, raised) = expect(c, behaviour, alive, raised)
          let got = call(owner, ledger, stop, c, behaviour)
          assert got == want
            as {
              string.inspect(Send(c, behaviour))
              <> " in "
              <> string.inspect(steps)
              <> ": "
              <> string.inspect(got)
            }
          #(alive, raised)
        }
      }
    })
  case alive {
    True -> {
      assert actor.call(owner, 5000, Commits) == sent
      let assert Ok(pid) = process.subject_owner(owner)
      process.unlink(pid)
      process.kill(pid)
    }
    False -> Nil
  }
}

fn expected_script(steps: List(Step)) -> #(Bool, Bool, Int, List(Behaviour)) {
  list.fold(steps, #(True, False, 0, []), fn(state, step) {
    let #(alive, raised, sent, script) = state
    case step {
      Raise -> #(alive, True, sent, script)
      Send(c, behaviour) -> {
        let #(_, message, alive, raised) = expect(c, behaviour, alive, raised)
        case message {
          True -> #(alive, raised, sent + 1, [behaviour, ..script])
          False -> #(alive, raised, sent, script)
        }
      }
    }
  })
}

fn idle_provider(started: Subject(process.Pid)) -> extension.Upstream {
  extension.Upstream(
    endpoint: "test",
    protocol: types.Responses,
    stream: fn(_, _) {
      let never = process.new_subject()
      process.send(started, process.self())
      let _: Nil = process.receive_forever(never)
      Error(types.Cancelled)
    },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images: types.any_images,
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
    keeps_threads: False,
  )
}

type Interrupt {
  OwnerDies
  StopRun
  RestartRequest
}

fn idle_provider_cleanup(interrupt: Interrupt) -> Nil {
  let owner = server(fn(_) { actor.continue(Nil) })
  let started = process.new_subject()
  let finished = process.new_subject()
  let stop = turn.latch()
  let upstream = session_run.stoppable(idle_provider(started), owner, stop)
  let worker =
    process.spawn_unlinked(fn() {
      let assert option.Some(_) = turn.await_open(stop)
      turn.begin_request(stop)
      process.send(
        finished,
        upstream.stream(
          types.Request("test", None, [], [], None, types.defaults),
          fn(_) { types.Continue },
        ),
      )
    })
  let worker_monitor = process.monitor(worker)
  let run =
    turn.new_run("run", worker, worker_monitor, stop, turn.Turn(None))
    |> turn.open(0)
  let assert Ok(helper) = process.receive(started, 10_000)
  let helper_monitor = process.monitor(helper)
  case interrupt {
    OwnerDies -> {
      let assert Ok(owner_pid) = process.subject_owner(owner)
      process.unlink(owner_pid)
      process.kill(owner_pid)
    }
    StopRun -> cancel_worker(stop, worker)
    RestartRequest -> turn.restart_request(run)
  }
  process.receive(finished, 10_000) |> should.equal(Ok(Error(types.Cancelled)))
  turn.raised(stop) |> should.equal(interrupt == StopRun)
  turn.take_request_restart(stop) |> should.equal(interrupt == RestartRequest)
  process.new_selector()
  |> process.select_specific_monitor(helper_monitor, fn(_) { Nil })
  |> process.selector_receive(10_000)
  |> should.equal(Ok(Nil))
  process.new_selector()
  |> process.select_specific_monitor(worker_monitor, fn(_) { Nil })
  |> process.selector_receive(10_000)
  |> should.equal(Ok(Nil))
  process.demonitor_process(helper_monitor)
  process.demonitor_process(worker_monitor)
  case interrupt {
    OwnerDies -> Nil
    StopRun | RestartRequest -> {
      let assert Ok(owner_pid) = process.subject_owner(owner)
      process.unlink(owner_pid)
      process.kill(owner_pid)
    }
  }
}

pub fn owner_death_cleans_up_an_idle_provider_helper_test() -> Nil {
  idle_provider_cleanup(OwnerDies)
}

pub fn cancellation_cleans_up_an_idle_provider_helper_test() -> Nil {
  idle_provider_cleanup(StopRun)
}

pub fn restart_cleans_up_an_idle_provider_helper_without_stopping_the_run_test_() -> albedo_property.Timed {
  use <- albedo_property.within(45)
  idle_provider_cleanup(RestartRequest)
}

fn unused_three(_: a, _: b, _: c) -> Owner {
  Unused
}

fn unused_two(_: a, _: b) -> Owner {
  Unused
}
