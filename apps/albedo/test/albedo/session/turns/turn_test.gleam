/// Late and cancelled run ownership cannot be reliably scheduled in E2E.
import albedo/observation/session_activity
import albedo/records/turn
import albedo_sdk/compaction
import albedo_sdk/session_info
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleeunit/should

fn run(id: String, work: turn.Work) -> turn.Run {
  let pid = process.spawn(fn() { Nil })
  turn.new_run(id, pid, process.monitor(pid), turn.latch(), work)
}

fn running(id: String) -> turn.Activity {
  turn.Running(run(id, turn.Turn(None)))
}

pub fn late_messages_from_an_old_run_are_not_owned_test() -> Nil {
  let activity = running("current")
  turn.owner(activity, "old") |> should.equal(None)
  turn.live(activity, "old") |> should.be_false
  turn.live(activity, "current") |> should.be_true
  turn.owner(turn.Resting, "current") |> should.equal(None)
}

// A cancelled run may still save completed tool results but may not publish
// or take queued input.
pub fn cancelled_run_still_owns_writes_but_is_not_live_test() -> Nil {
  let activity = turn.cancel(running("a"), [])
  turn.live(activity, "a") |> should.be_false
  let assert Some(owned) = turn.owner(activity, "a")
  owned.cancelled |> should.be_true
  turn.cancel(turn.Resting, []) |> should.equal(turn.Resting)
}

// A turn shows compacting while its worker compacts ahead of a request, and
// returns to its stage when the request's context is recorded.
pub fn a_turn_shows_compacting_until_its_request_is_prepared_test() -> Nil {
  let phase = fn(activity) {
    session_activity.status(activity, False, None).phase
  }
  let activity = turn.committed(running("a"), "a", session_info.Tool)
  phase(activity) |> should.equal(session_activity.Running)
  let compacting =
    turn.progress(activity, "a", compaction.CompactionStarted("coding-lcm"), 1)
  phase(compacting) |> should.equal(session_activity.Compacting)
  turn.clear_compaction(compacting, "old") |> should.equal(compacting)
  turn.progress(compacting, "old", compaction.StepCompleted, 2)
  |> should.equal(compacting)
  let cancelled = turn.cancel(compacting, [])
  turn.progress(cancelled, "a", compaction.StepCompleted, 2)
  |> should.equal(cancelled)
  let with_calls =
    turn.progress(compacting, "a", compaction.CallStarted, 2)
    |> turn.progress("a", compaction.CallStarted, 2)
    |> turn.progress("a", compaction.CallFinished, 3)
  let assert Some(progress) =
    session_activity.status(with_calls, False, None).compaction
  progress.active |> should.equal(1)
  let cleared_calls =
    turn.progress(with_calls, "a", compaction.CallFinished, 4)
    |> turn.progress("a", compaction.CallFinished, 5)
  let assert Some(progress) =
    session_activity.status(cleared_calls, False, None).compaction
  progress.active |> should.equal(0)
  phase(turn.clear_compaction(compacting, "a"))
  |> should.equal(session_activity.Running)
  phase(turn.committed(compacting, "a", session_info.Model))
  |> should.equal(session_activity.Generating)
}

pub fn unquiet_clears_only_the_quiet_slot_test() -> Nil {
  turn.quiet(turn.Resting, None, False) |> should.be_false
  let active = running("a")
  let assert turn.Running(run) = active
  turn.quieted(run.stop) |> should.be_false
  turn.quiet(active, None, False) |> should.be_true
  turn.quieted(run.stop) |> should.be_true
  turn.raised(run.stop) |> should.be_false
  turn.unquiet(run.stop)
  turn.quieted(run.stop) |> should.be_false
  turn.raised(run.stop) |> should.be_false
}

pub fn quieting_a_named_turn_leaves_any_other_alone_test() -> Nil {
  let active = running("current")
  let assert turn.Running(run) = active
  assert !turn.quiet(active, Some("ended"), False)
  assert !turn.quiet(turn.Resting, Some("ended"), False)
  assert !turn.quieted(run.stop)
  assert turn.quiet(active, Some("current"), False)
  assert turn.quieted(run.stop)
}

pub fn ending_quietly_keeps_a_turn_waiting_for_its_answer_test() -> Nil {
  let active = running("a")
  let assert turn.Running(run) = active
  assert turn.quiet(active, None, False)
  assert !turn.waiting(run.stop)
  assert turn.quiet(active, None, True)
  assert turn.quiet(active, None, False)
  assert turn.waiting(run.stop)
  turn.unquiet(run.stop)
  assert !turn.waiting(run.stop)
  assert !turn.quieted(run.stop)
}

pub fn repeated_interrupt_preserves_the_tools_cut_off_by_the_first_test() -> Nil {
  let activity = turn.cancel(running("a"), ["python"])
  // The session clears live tool progress after the first interrupt.
  let retried = turn.cancel(activity, [])
  let assert Some(owned) = turn.owner(retried, "a")
  owned.cut_off |> should.equal(["python"])
}

pub fn only_the_request_or_the_restart_can_win_test() -> Nil {
  let active = run("run", turn.Turn(None))
  let active = turn.Run(..active, opened: True)
  int.range(from: 0, to: 5, with: Nil, run: fn(_, index) {
    let request = turn.begin_request(active.stop)
    turn.claim_request(request, fn() { False }) |> should.be_true

    let request = turn.begin_request(active.stop)
    turn.request_restartable(active) |> should.equal(index < 3)
    turn.restart_request(active)
    turn.restart_request(active)
    turn.claim_request(request, fn() { index != 1 })
    |> should.equal(index >= 3)
    turn.take_request_restart(active.stop) |> should.equal(index < 3)
    turn.take_request_restart(active.stop) |> should.be_false
    // the abandoned helper still has its old request token.
    turn.begin_request(active.stop)
    turn.claim_request(request, fn() { True }) |> should.equal(index >= 3)
  })

  process.demonitor_process(active.monitor)

  let visible = run("visible", turn.Turn(None))
  let visible = turn.Run(..visible, opened: True)
  let request = turn.begin_request(visible.stop)
  turn.request_restartable(visible) |> should.be_true
  turn.claim_request(request, fn() { True }) |> should.be_true
  turn.restart_request(visible)
  turn.take_request_restart(visible.stop) |> should.be_false
  // output sealed only that request: the turn's next one restarts again.
  turn.begin_request(visible.stop)
  turn.request_restartable(visible) |> should.be_true
  turn.restart_request(visible)
  turn.take_request_restart(visible.stop) |> should.be_true
  process.demonitor_process(visible.monitor)
}

// A follow-up restarts the turn's request whether it lands while the worker
// still prepares it or while the model thinks, and either way the provider's
// answer to the stale request is never claimed.
pub fn a_follow_up_restarts_a_preparing_or_thinking_request_test() -> Nil {
  [False, True]
  |> list.each(fn(thinking) {
    let active = run("run", turn.Turn(None))
    let begin = fn() {
      case thinking {
        True -> Some(turn.begin_request(active.stop))
        False -> None
      }
    }
    let early = begin()
    turn.request_restartable(active) |> should.be_true
    turn.restart_request(active)
    turn.request_restartable(active) |> should.be_false
    let request =
      option.lazy_unwrap(early, fn() { turn.begin_request(active.stop) })
    turn.restart_pending(active.stop) |> should.be_true
    turn.claim_request(request, fn() { True }) |> should.be_false
    turn.take_request_restart(active.stop) |> should.be_true
    // the rebuilt request prepares again, so the next follow-up restarts it.
    turn.request_restartable(active) |> should.be_true
    process.demonitor_process(active.monitor)
  })
}

pub fn user_stop_beats_a_pending_request_restart_test() -> Nil {
  let active = run("run", turn.Turn(None))
  let active = turn.Run(..active, opened: True)
  let request = turn.begin_request(active.stop)
  turn.restart_request(active)
  turn.restart_pending(active.stop) |> should.be_true
  let _ = turn.cancel(turn.Running(active), [])
  turn.claim_request(request, fn() { True }) |> should.be_false
  turn.take_request_restart(active.stop) |> should.be_false
  process.demonitor_process(active.monitor)
}
