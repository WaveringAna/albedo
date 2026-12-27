//// A helper that writes past its output cap answers `Overflowed` however its
//// run ends: a run cancelled after overflowing must not read as a timeout,
//// which hooks treat as a failure to ask and proceed past.

import albedo_ports
import albedo_sdk/helper
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string

/// How the stand-in helper ends once it has written its output.
type Ending {
  /// It exits with this status by itself.
  Exits(Int)
  /// It waits for the cancellation byte, then exits with this status.
  ExitsOnCancel(Int)
}

pub fn an_overflow_survives_the_end_of_the_run_test() -> Nil {
  let cap = 1000
  use #(written, ending, expected) <- list.each([
    #(5000, ExitsOnCancel(7), helper.Overflowed(7)),
    #(5000, ExitsOnCancel(125), helper.Overflowed(125)),
    #(5000, Exits(3), helper.Overflowed(3)),
    #(500, ExitsOnCancel(7), helper.TimedOut),
    #(500, ExitsOnCancel(125), helper.StartFailed("")),
    #(500, Exits(3), helper.Exited(3, string.repeat(" ", 499) <> "x")),
  ])
  let end = case ending {
    Exits(status) -> "exit " <> int.to_string(status)
    ExitsOnCancel(status) ->
      "head -c 1 >/dev/null; exit " <> int.to_string(status)
  }
  let script =
    "read -r request; printf '%" <> int.to_string(written) <> "s' x; " <> end
  let port =
    albedo_ports.open("/bin/sh", [
      albedo_ports.Args(["-c", script]),
      albedo_ports.ExitStatus,
      albedo_ports.Binary,
    ])
  let caller = process.spawn_unlinked(fn() { process.sleep_forever() })
  let watched = process.monitor(caller)
  let outcome = helper.drive(port, "request", 500, cap, watched)
  process.demonitor_process(watched)
  process.kill(caller)
  case expected, outcome {
    // Cleanup failure's reason is prose; only its kind is the contract.
    helper.StartFailed(_), helper.StartFailed(_) -> Nil
    _, _ -> {
      assert outcome == expected
    }
  }
}
