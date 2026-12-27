//// One-shot Python helpers: runs a script of the kernel's Python tree with
//// the daemon's interpreter and cleaned environment, through the host's
//// `open_kernel_script` (`sdk/host_resources`), sends it one request line
//// on stdin and collects its stdout until it exits. The helper is tied to
//// the calling process: if the caller dies or the wait runs out first, the
//// owner requests cancellation and waits up to five seconds for the Python
//// helper to kill its registered command groups. Cleanup failure is
//// StartFailed, unless the helper had already overflowed its output.
////
//// A lifetime owner process holds the port. It watches the caller before
//// opening the port, so a caller that dies at any point cancels the helper.
//// Cancellation is one NUL byte on the helper's control stream.
////
//// `open` starts a long-running helper the same way and hands its port to
//// the caller, which reads and closes it itself.

import albedo_bytes
import albedo_bytes/term
import albedo_clock
import albedo_ports
import albedo_protect
import albedo_sdk/host_resources
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor}
import gleam/int
import gleam/list
import gleam/result

/// How a helper run ended.
pub type Outcome {
  /// The helper exited with `status`, having written `output` to stdout,
  /// decoded with U+FFFD for ill-formed UTF-8.
  Exited(status: Int, output: String)
  /// The helper wrote more than 16 MiB to stdout. Its output is dropped,
  /// not cut: a caller must not act on part of an answer. A run that
  /// overflowed answers this however it ends, including when it is then
  /// cancelled. `status` is the helper's exit status, or 125, the status of
  /// failed cleanup, when no exit status arrived.
  Overflowed(status: Int)
  /// Startup or cancellation cleanup failed.
  StartFailed(reason: String)
  /// The helper did not exit within the wait.
  TimedOut
}

/// How much stdout a helper may write. The helpers bound what they print,
/// so this only guards against one that does not: past it the owner drops
/// what it kept and what arrives, and answers `Overflowed`.
const max_output_bytes = 16_777_216

/// How long cancellation waits for the helper to exit.
const cancel_wait_ms = 5000

/// Runs `script`, a file name in the kernel's Python tree, with `request`
/// and a newline on its stdin, waiting at most `wait` milliseconds. `label`
/// names the OS process (`albedo-<label>`). The helper's stderr is not
/// collected. Without installed host resources it is `StartFailed`.
pub fn run(
  script script: String,
  label label: String,
  request request: String,
  wait wait: Int,
) -> Outcome {
  run_capped(script, label, request, wait, max_output_bytes)
}

/// Starts `script`, a file name in the kernel's Python tree, as a helper the
/// calling process reads itself. The caller owns the port: closing it ends
/// the helper's stdin. `environment` is added to the helper's cleaned
/// environment and `settings` to the port's, such as packet framing. The
/// error says why the helper could not start.
pub fn open(
  script script: String,
  label label: String,
  environment environment: List(#(String, String)),
  settings settings: List(albedo_ports.Setting),
) -> Result(Port, String) {
  host_resources.open_kernel_script(host_resources.PythonScript(
    script:,
    label:,
    environment:,
    settings:,
  ))
  |> result.map_error(host_resources.describe)
}

/// `run` with `cap` bytes of stdout in place of 16 MiB.
@internal
pub fn run_capped(
  script: String,
  label: String,
  request: String,
  wait: Int,
  cap: Int,
) -> Outcome {
  let caller = process.self()
  let reply = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let watched = process.monitor(caller)
      process.send(reply, run_owned(script, label, request, wait, cap, watched))
    })
  let owned = process.monitor(owner)
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(owned, fn(down) {
      StartFailed(albedo_protect.describe(exit_term(down.reason)))
    })
    |> process.selector_receive_forever
  process.demonitor_process(owned)
  answer
}

fn run_owned(
  script: String,
  label: String,
  request: String,
  wait: Int,
  cap: Int,
  caller: Monitor,
) -> Outcome {
  case
    host_resources.open_kernel_script(
      host_resources.PythonScript(
        script:,
        label:,
        environment: [],
        settings: [],
      ),
    )
  {
    Error(error) -> StartFailed(host_resources.describe(error))
    Ok(port) -> drive(port, request, wait, cap, caller)
  }
}

/// Sends `request` to the helper on `port`, which this process owns, and
/// collects its answer as `run_capped` does, cancelling it if `caller` goes
/// down.
@internal
pub fn drive(
  port: Port,
  request: String,
  wait: Int,
  cap: Int,
  caller: Monitor,
) -> Outcome {
  case command(port, bit_array.from_string(request <> "\n")) {
    Error(reason) -> cancel(port, Within([], 0), StartFailed(reason))
    Ok(Nil) ->
      collect(
        port,
        caller,
        Within([], 0),
        cap,
        albedo_clock.monotonic_ms() + wait,
      )
  }
}

/// What the owner keeps of the helper's stdout: all of it while it is within
/// the cap, and only that it overflowed once it is past it.
type Collected {
  Within(output: List(BitArray), size: Int)
  Overflow
}

/// `collected` with `data` added, or `Overflow` once past `cap`.
fn take(collected: Collected, data: BitArray, cap: Int) -> Collected {
  case collected {
    Overflow -> Overflow
    Within(output, size) -> {
      let size = size + bit_array.byte_size(data)
      case size > cap {
        True -> Overflow
        False -> Within([data, ..output], size)
      }
    }
  }
}

/// `outcome`, unless the helper overflowed: then `Overflowed` with `status`.
fn unless_overflowed(
  collected: Collected,
  status: Int,
  outcome: Outcome,
) -> Outcome {
  case collected {
    Overflow -> Overflowed(status)
    Within(..) -> outcome
  }
}

/// What reaches the owner while it holds the port.
type Event {
  Data(BitArray)
  Status(Int)
  PortExited(reason: Dynamic)
  CallerDown
  Other
}

fn events(port: Port, caller: Result(Monitor, Nil)) -> process.Selector(Event) {
  let selector =
    process.new_selector()
    |> process.select_record(port, 1, fn(message) {
      case decode.run(message, decode.at([1], port_message())) {
        Ok(event) -> event
        Error(_) -> Other
      }
    })
    |> process.select_record(atom.create("EXIT"), 2, fn(message) {
      let port = term.to_dynamic(port)
      case decode.run(message, decode.at([1], decode.dynamic)) {
        Ok(from) if from == port ->
          case decode.run(message, decode.at([2], decode.dynamic)) {
            Ok(reason) -> PortExited(reason)
            Error(_) -> Other
          }
        _ -> Other
      }
    })
  case caller {
    Ok(caller) ->
      process.select_specific_monitor(selector, caller, fn(_) { CallerDown })
    Error(Nil) -> selector
  }
}

/// `{data, Bytes}` or `{exit_status, Status}` from the port.
fn port_message() -> decode.Decoder(Event) {
  use tag <- decode.field(0, atom.decoder())
  case atom.to_string(tag) {
    "data" ->
      decode.field(1, decode.bit_array, fn(data) { decode.success(Data(data)) })
    "exit_status" ->
      decode.field(1, decode.int, fn(status) { decode.success(Status(status)) })
    _ -> decode.failure(Other, "port message")
  }
}

fn collect(
  port: Port,
  caller: Monitor,
  collected: Collected,
  cap: Int,
  deadline: Int,
) -> Outcome {
  case
    process.selector_receive(
      events(port, Ok(caller)),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
    )
  {
    Ok(Data(data)) ->
      collect(port, caller, take(collected, data, cap), cap, deadline)
    Ok(Status(status)) ->
      case collected {
        Overflow -> Overflowed(status)
        Within(output, _) ->
          Exited(
            status,
            albedo_bytes.utf8_lossy(bit_array.concat(list.reverse(output))),
          )
      }
    Ok(CallerDown) | Error(Nil) -> cancel(port, collected, TimedOut)
    Ok(PortExited(reason)) ->
      unless_overflowed(
        collected,
        cleanup_failed,
        StartFailed(albedo_protect.describe(reason)),
      )
    Ok(Other) -> collect(port, caller, collected, cap, deadline)
  }
}

/// The status a helper exits with when its command cleanup failed.
const cleanup_failed = 125

/// Asks the helper to cancel, then waits for it to exit. Status 125 means its
/// command cleanup failed. A helper that had overflowed answers `Overflowed`
/// whatever its cancellation gives.
fn cancel(port: Port, collected: Collected, outcome: Outcome) -> Outcome {
  let _sent = command(port, <<0>>)
  settle(port, collected, outcome, albedo_clock.monotonic_ms() + cancel_wait_ms)
}

fn settle(
  port: Port,
  collected: Collected,
  outcome: Outcome,
  deadline: Int,
) -> Outcome {
  case
    process.selector_receive(
      events(port, Error(Nil)),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
    )
  {
    Ok(Data(_)) | Ok(Other) | Ok(CallerDown) ->
      settle(port, collected, outcome, deadline)
    Ok(Status(status)) if status == cleanup_failed ->
      unless_overflowed(
        collected,
        status,
        StartFailed("helper command cleanup failed"),
      )
    Ok(Status(status)) -> unless_overflowed(collected, status, outcome)
    Ok(PortExited(reason)) ->
      case reason == atom.to_dynamic(atom.create("normal")) {
        True -> settle(port, collected, outcome, deadline)
        False ->
          unless_overflowed(
            collected,
            cleanup_failed,
            StartFailed(albedo_protect.describe(reason)),
          )
      }
    Error(Nil) -> {
      albedo_ports.close(port)
      unless_overflowed(
        collected,
        cleanup_failed,
        StartFailed("helper cleanup did not acknowledge cancellation"),
      )
    }
  }
}

/// The exit reason as the native term it was.
fn exit_term(reason: process.ExitReason) -> Dynamic {
  case reason {
    process.Normal -> atom.to_dynamic(atom.create("normal"))
    process.Killed -> atom.to_dynamic(atom.create("killed"))
    process.Abnormal(reason) -> reason
  }
}

/// Writes `data` to the port. A closed port is an error naming why.
fn command(port: Port, data: BitArray) -> Result(Nil, String) {
  albedo_ports.send(port, bytes_tree.from_bit_array(data))
}
