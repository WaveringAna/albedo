//// The retry ladder of a provider call: which failures are sent again, how
//// long each waits, and what a broken stream leaves for the turn to resume.

import albedo/agent/model_loop/faults.{type Faults}
import albedo/agent/model_loop/model_request
import albedo/agent/model_loop/retry_metrics
import albedo/observation/events as view
import albedo/records/storage/requests
import albedo/records/turn
import albedo_clock
import albedo_env/log
import albedo_model as types
import albedo_sdk/transcript
import gleam/bool
import gleam/erlang/process
import gleam/int

/// How a provider call ended for its turn.
pub type Attempt(a) {
  Answered(a)
  Restarted
  /// Resume at attempt `next` from the rows committed during recovery.
  Resumed(kept: List(transcript.Entry), next: Int, faults: Faults)
}

/// What a turn commits before it resumes a failed call.
pub type Recovery {
  NoteOnly(String)
  KeepOutput(String)
}

/// Attempts per provider call. Waits double from 250ms, so the last retry
/// comes about 32s after the first failure: long enough to outlast a network
/// handoff or a host whose ephemeral ports sit in TIME_WAIT.
pub const attempts = 8

/// Reissue transient transport and gateway failures. A failed attempt that
/// showed nothing is sent again as it was; one that showed output keeps it
/// through `salvage`, and the call resumes from it instead. The first answer
/// of a step that loops leaves only a note: its calls never ran, and a model
/// that reads its own repeats may start on another.
/// `sleep` waits out each backoff for the error that triggered it.
pub fn retry_stream(
  run: fn(Int) -> Result(a, types.Error),
  publish: fn(view.Event) -> Bool,
  run_id: String,
  reset_progress: fn(Int) -> Nil,
  salvage: fn(Recovery) -> Result(List(transcript.Entry), String),
  sleep: fn(types.Error, Int) -> Nil,
  attempt: Int,
  spent: Faults,
) -> Result(Attempt(a), types.Error) {
  case run(attempt) {
    Ok(value) -> Ok(Answered(value))
    Error(error) -> {
      let dropped = faults.first_loop(spent, error)
      let spent = faults.add(spent, error)
      use <- bool.guard(
        when: attempt >= attempts
          || !model_request.retryable(error)
          || !faults.forgiven(spent),
        return: Error(error),
      )
      let reason = model_request.retry_reason(error)
      let delay = int.bitwise_shift_left(250, attempt - 1)
      // Before the retry notice, which discards the attempt's live output.
      let note = model_request.cut_off(error)
      let recovery = case dropped {
        True -> NoteOnly(note)
        False -> KeepOutput(note)
      }
      let kept = case salvage(recovery) {
        Ok(kept) -> kept
        Error(error) -> {
          log.warning(
            "keeping a broken stream's output failed for run "
            <> run_id
            <> ": "
            <> error,
          )
          []
        }
      }
      use <- bool.guard(
        when: !publish(view.Retry(run_id, attempt + 1, reason, delay)),
        return: Error(types.Cancelled),
      )
      reset_progress(attempt)
      sleep(error, delay)
      case kept {
        [] ->
          retry_stream(
            run,
            publish,
            run_id,
            reset_progress,
            salvage,
            sleep,
            attempt + 1,
            spent,
          )
        kept -> Ok(Resumed(kept, attempt + 1, spent))
      }
    }
  }
}

/// Wait out a retry's backoff, or less once the run is stopped. A stop raises
/// the worker's latch and wakes it (`turn.cancel` and `turn.cancel_call`), so
/// the wait ends at once and the next attempt finds the run cancelled, rather
/// than holding an interrupted turn for up to 16 s.
pub fn backoff(kind: requests.Kind, error: types.Error, delay_ms: Int) -> Nil {
  let wait = fn() {
    process.new_selector()
    |> turn.select_stop(Nil)
    |> process.selector_receive(albedo_clock.delay_ms(delay_ms))
  }
  case kind {
    requests.Turn -> retry_metrics.backoff(error, wait)
    _ -> {
      let _woken = wait()
      Nil
    }
  }
}
