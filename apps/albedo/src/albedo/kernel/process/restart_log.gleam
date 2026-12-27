//// One structured daemon-log line per kernel stop or restart.
////
//// A session's kernel can end for several reasons: the memory budget evicts
//// it, its process dies, a boot fails, the daemon swaps it for one on the
//// current bundle, a cell's threads outlive the memory cap, or a person asks
//// for a restart. Each of those is decided in a different place, and before
//// this module only some of them left anything in `daemon.log`: the copied
//// user-facing notice, or one hand-written sentence. This module owns the
//// cause names and the line, so a reader can tell what happened and why.
////
//// The line is always written on a stop the daemon decided on, through
//// `log`. A path that cannot say why the process went away records the exit
//// status or signal it does have; `Unknown` is for one that has neither.

import albedo_clock
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Why a session's kernel stopped or was replaced.
pub type Cause {
  /// The kernel budget released it to stay under its limit.
  Budget
  /// Its process exited with this status, and nothing says a signal did it.
  Exit(Int)
  /// Its process ended on this signal, as the kernel's own log says.
  Signal(String)
  /// A boot failed before the kernel could serve.
  StartupFailed
  /// The daemon replaced it with one on the current bundle, modules, or
  /// protocol.
  Upgrade
  /// Cell threads kept it past the memory cap that interrupted the cell.
  CapExceeded
  /// It could not answer, so the daemon ended it: a wedged kernel, or a cell
  /// that outlived its deadline.
  Unresponsive
  /// The session let an idle kernel go with nothing pressing it, as its rest
  /// timer does; the namespace was saved first.
  Idle
  /// A person, or a session command acting for one, stopped or replaced it.
  User
  /// It ended with nothing saying why.
  Unknown
}

/// The `cause=` value of the line.
pub fn label(cause: Cause) -> String {
  case cause {
    Budget -> "budget"
    Exit(status) -> "exit:" <> int.to_string(status)
    Signal(name) -> "signal:" <> name
    StartupFailed -> "startup_failed"
    Upgrade -> "upgrade"
    CapExceeded -> "cap_exceeded"
    Unresponsive -> "unresponsive"
    Idle -> "idle"
    User -> "user"
    Unknown -> "unknown"
  }
}

/// How a kernel's process went away: the status the daemon saw, if any, and
/// the line the kernel's own log left about it. A death note naming a signal
/// wins over the status: a kernel killed by SIGTERM reports a status no reader
/// can explain, while its log names the signal.
pub fn cause_of_death(status: Option(Int), death: Option(String)) -> Cause {
  case death, status {
    Some(note), _ ->
      case signal(note) {
        Some(name) -> Signal(name)
        None -> status_cause(status)
      }
    None, _ -> status_cause(status)
  }
}

fn status_cause(status: Option(Int)) -> Cause {
  case status {
    Some(status) -> Exit(status)
    None -> Unknown
  }
}

/// The signal a kernel's death note names, as in `received SIGTERM`.
pub fn signal(note: String) -> Option(String) {
  case string.split(note, "received SIG") {
    [_, rest, ..] ->
      case
        rest
        |> string.to_graphemes
        |> list.take_while(fn(letter) {
          string.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ", letter)
        })
        |> string.concat
      {
        "" -> None
        name -> Some("SIG" <> name)
      }
    _ -> None
  }
}

/// The line, with the time it is written.
pub fn describe(
  session: String,
  old: Option(String),
  new: Option(String),
  cause: Cause,
  uptime_ms: Option(Int),
) -> String {
  text(session, old, new, cause, uptime_ms, albedo_clock.system_ms())
}

/// The line for a stop at `at`, milliseconds since the epoch. `old` is the
/// kernel that ended and `new` the one replacing it, each when known.
pub fn text(
  session: String,
  old: Option(String),
  new: Option(String),
  cause: Cause,
  uptime_ms: Option(Int),
  at: Int,
) -> String {
  "kernel: restart session="
  <> session
  <> " instance="
  <> instance(old)
  <> "->"
  <> instance(new)
  <> " cause="
  <> label(cause)
  <> " uptime="
  <> uptime(uptime_ms)
  // The daemon samples a kernel's resident size but keeps no peak of it, so
  // the field is unknown rather than measured.
  <> " rss_peak=?"
  <> " at="
  <> albedo_clock.utc_iso(at)
}

fn instance(value: Option(String)) -> String {
  case value {
    Some(value) if value != "" -> value
    _ -> "?"
  }
}

/// Whole seconds, as the line writes them.
fn uptime(milliseconds: Option(Int)) -> String {
  case milliseconds {
    Some(milliseconds) -> int.to_string(int.max(0, milliseconds) / 1000) <> "s"
    None -> "?"
  }
}

/// Writes the line to the daemon log, beside its other owner lines.
pub fn log(line: String) -> Nil {
  io.println(line)
  Nil
}
