//// Verdicts on a kernel that stops answering its liveness pings, and what
//// the driver tells the log and a waiting model about it. The driver owns
//// the pings, timers, and every effect.
////
//// A verdict informs and a deadline ends. Native code holding the
//// interpreter may still return, and ending it would lose the namespace, so
//// nothing is ended on the verdict alone. A cell's deadline ends it, here or
//// in the kernel. A kernel nothing bounds that is asleep or stopped is given
//// the idle limit, as an orphan is.

import albedo/kernel/process/process_probe.{type Sample}
import albedo_clock
import albedo_env
import gleam/float
import gleam/int
import gleam/option.{type Option, None, Some}

/// Under a twentieth of the window on the CPU is asleep.
const asleep_cpu_divisor = 20

/// `ALBEDO_IDLE_SECONDS` without a usable value: 10 minutes.
const default_idle_seconds = 600

/// The longest idle limit: a week.
const max_idle_seconds = 604_800

/// `albedo_cells.BACKGROUND_SECONDS` without a usable value.
const default_background_seconds = 60.0

/// Why a kernel is not answering. Erlang reads these as the atoms
/// `unresponsive`, `gone`, `stopped`, `asleep`, and `spinning`.
pub type Verdict {
  /// No reading explains it: a remote kernel, or an unreadable process.
  Unresponsive
  /// The process is gone. The relay reports the closed socket in a moment.
  Gone
  /// The process is stopped (SIGSTOP) or a zombie.
  Stopped
  /// Holding the interpreter without using the CPU: a C call that blocks
  /// with the GIL held, so nothing will come out of it.
  Asleep
  /// Native code computing with the GIL held, which may finish, so only its
  /// deadline ends it.
  Spinning
}

/// The CPU window: when the first unanswered ping was counted and the CPU
/// time then. CPU time is compared across the window from the first miss.
pub type Window =
  Option(#(Int, Int))

/// The window after a miss at `now`: opened by the first sample with a CPU
/// time, then kept.
pub fn window(kept: Window, sample: Sample, now: Int) -> Window {
  case kept, sample {
    None, process_probe.Live(Some(cpu))
    | None, process_probe.Halted(Some(cpu))
    -> Some(#(now, cpu))
    _, _ -> kept
  }
}

/// The verdict on a kernel whose pings went unanswered, from its process
/// sampled at `now`. A remote process cannot be looked at from here.
pub fn classify(
  remote: Bool,
  sample: Sample,
  window: Window,
  now: Int,
) -> Verdict {
  case remote, sample, window {
    True, _, _ -> Unresponsive
    _, process_probe.Vanished, _ -> Gone
    _, process_probe.Halted(_), _ -> Stopped
    _, process_probe.Live(Some(cpu)), Some(#(since, first)) if now > since ->
      case { cpu - first } * asleep_cpu_divisor < now - since {
        True -> Asleep
        False -> Spinning
      }
    _, _, _ -> Unresponsive
  }
}

/// Milliseconds since the first unanswered ping, or 0 before one.
pub fn silent_ms(window: Window, now: Int) -> Int {
  case window {
    Some(#(since, _)) -> now - since
    None -> 0
  }
}

/// CPU milliseconds the process used across the window, when known.
pub fn cpu_used(window: Window, sample: Sample) -> Option(Int) {
  case window, sample {
    Some(#(_, first)), process_probe.Live(Some(cpu))
    | Some(#(_, first)), process_probe.Halted(Some(cpu))
    -> Some(cpu - first)
    _, _ -> None
  }
}

/// Whether a kernel past the idle limit with nothing bounding it is ended:
/// asleep or stopped, with no cell waited for and none backgrounded here.
pub fn idle(verdict: Verdict, unbounded: Bool, silent_ms: Int) -> Bool {
  case verdict {
    Asleep | Stopped ->
      unbounded && silent_ms >= albedo_clock.delay_ms(idle_limit_ms())
    _ -> False
  }
}

/// `ALBEDO_IDLE_SECONDS` as the daemon reads it: 10 minutes, clamped to
/// between a second and a week, in milliseconds.
pub fn idle_limit_ms() -> Int {
  let seconds = case albedo_env.lookup("ALBEDO_IDLE_SECONDS") {
    Some(text) ->
      case int.parse(text) {
        Ok(seconds) -> int.clamp(seconds, 1, max_idle_seconds)
        Error(Nil) -> default_idle_seconds
      }
    None -> default_idle_seconds
  }
  seconds * 1000
}

/// The kernel's own background threshold (`albedo_cells.BACKGROUND_SECONDS`),
/// in milliseconds, at least 10.
pub fn background_threshold_ms() -> Int {
  let seconds = case albedo_env.lookup("ALBEDO_CELL_BACKGROUND_SECONDS") {
    Some(text) ->
      case float.parse(text) {
        Ok(seconds) -> seconds
        Error(Nil) ->
          case int.parse(text) {
            Ok(seconds) -> int.to_float(seconds)
            Error(Nil) -> default_background_seconds
          }
      }
    None -> default_background_seconds
  }
  float.round(float.max(0.01, seconds) *. 1000.0)
}

/// The output of the cell answered when a kernel past its idle limit ends.
pub fn idle_note(verdict: Verdict, silent_ms: Int) -> String {
  "[the python kernel had not answered for "
  <> silent_seconds(silent_ms)
  <> " s with nothing bounding it: "
  <> holding(verdict)
  <> "."
  <> replaced
}

/// The output of a cell that ran past its deadline and ignored the
/// interrupt. `timeout_ms` is the cell's deadline when known, and `verdict`
/// the probe's when the kernel stopped answering.
pub fn deadline_note(
  id: String,
  timeout_ms: Option(Int),
  verdict: Option(Verdict),
) -> String {
  let timeout = case timeout_ms {
    Some(ms) -> int.to_string(ms / 1000)
    None -> "its"
  }
  let why = case verdict {
    Some(verdict) -> holding(verdict)
    None -> "an interrupt caught and ignored"
  }
  "[cell "
  <> id
  <> " ran past its deadline of "
  <> timeout
  <> " s and did not stop when interrupted ("
  <> why
  <> ")."
  <> replaced
}

/// The output of a waited-for cell answered as backgrounded because the
/// kernel cannot send its own background notice.
pub fn unresponsive_note(
  verdict: Verdict,
  id: String,
  timeout_ms: Int,
  silent_ms: Int,
) -> String {
  let doing = case verdict {
    Asleep ->
      "using no CPU: native code is holding the interpreter while blocked (a C call waiting with the GIL held)"
    _ ->
      "native code is holding the interpreter (a C extension loop, catastrophic regex backtracking, a huge sort)"
  }
  "[cell "
  <> id
  <> " is still running, but the kernel has not answered for "
  <> silent_seconds(silent_ms)
  <> " s, "
  <> doing
  <> ", so it cannot report output, be interrupted, or "
  <> "send its own background notice. it ends at its deadline ("
  <> int.to_string(timeout_ms / 1000)
  <> " s), when albedo ends and replaces the kernel if it still has not answered; the user can "
  <> "/kernel restart it sooner. give the user a short status report and end your turn; the session "
  <> "wakes when the cell ends.]"
}

const replaced =
  " albedo ended the kernel and its jobs. the next cell starts a fresh kernel and restores the variables last saved to disk; check side effects before rerunning anything.]"

fn silent_seconds(silent_ms: Int) -> String {
  int.to_string(int.max(1, silent_ms / 1000))
}

fn holding(verdict: Verdict) -> String {
  case verdict {
    Asleep ->
      "native code was holding the interpreter while blocked, using no CPU (a C call waiting with the GIL held)"
    Stopped -> "the process was stopped (SIGSTOP, or a zombie)"
    Spinning ->
      "native code was holding the interpreter at full CPU (a C extension loop, catastrophic regex backtracking, a huge sort)"
    Unresponsive | Gone -> "native code was holding the interpreter"
  }
}
