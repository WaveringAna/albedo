//// What a local kernel's process is doing, read from `/proc` on Linux and
//// from `ps` elsewhere. A remote kernel's pid is another machine's, so the
//// driver never asks about one.

import albedo/kernel/process/recovery
import albedo_file
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// The bound on each wait for `ps`.
const ps_wait_ms = 4000

/// Clock ticks a second in `/proc/<pid>/stat` on every Linux that matters.
const tick_ms = 10

/// A process's state and CPU time.
pub type Sample {
  /// Running or asleep, with its CPU time in milliseconds when readable.
  Live(cpu_ms: Option(Int))
  /// Stopped (SIGSTOP) or a zombie.
  Halted(cpu_ms: Option(Int))
  /// There is no such process.
  Vanished
  /// The process could not be read, or is not local.
  Unsampled
}

/// A local process's state and cumulative CPU time.
pub fn sample(pid: Int) -> Sample {
  case read(pid) {
    Stat(stat) -> sample_stat(stat)
    Absent -> Vanished
    NoProc ->
      case ps(["-o", "state=,time=", "-p", int.to_string(pid)]) {
        Listed(output) ->
          case words(output) {
            [state, time, ..] -> stated(state, cpu_ms(time))
            _ -> Unsampled
          }
        Unlisted -> Vanished
        Unanswered -> Unsampled
      }
    Unreadable -> Unsampled
  }
}

fn sample_stat(stat: String) -> Sample {
  case fields(stat) {
    [state, ..rest] ->
      case list.drop(rest, 10) {
        [user, system, ..] -> stated(state, stat_cpu_ms(user, system))
        _ -> Unsampled
      }
    [] -> Unsampled
  }
}

fn stat_cpu_ms(user: String, system: String) -> Option(Int) {
  case int.parse(user), int.parse(system) {
    Ok(user), Ok(system) -> Some({ user + system } * tick_ms)
    _, _ -> None
  }
}

/// How a process that sent no hello is doing: gone, stopped (stopped or a
/// zombie), or busy, which includes a state that could not be read.
pub fn reachability(pid: Int) -> recovery.Reachability {
  case state(pid) {
    Error(Nil) -> recovery.Busy
    Ok(None) -> recovery.Gone
    Ok(Some(letter)) ->
      case halted(letter) {
        True -> recovery.Stopped
        False -> recovery.Busy
      }
  }
}

/// Whether a process with this pid exists. An unreadable one is taken to.
pub fn exists(pid: Int) -> Bool {
  state(pid) != Ok(None)
}

/// ps's cumulative CPU time, `[[hours:]minutes:]seconds[.hundredths]`, in
/// milliseconds.
pub fn cpu_ms(time: String) -> Option(Int) {
  string.split(time, ":")
  |> list.try_fold(0.0, fn(total, part) {
    use seconds <- result.map(case float.parse(part) {
      Ok(seconds) -> Ok(seconds)
      Error(Nil) -> int.parse(part) |> result.map(int.to_float)
    })
    total *. 60.0 +. seconds
  })
  |> result.map(fn(seconds) { float.round(seconds *. 1000.0) })
  |> option.from_result
}

/// The state letter: `Ok(None)` when there is no such process, `Error(Nil)`
/// when it could not be read.
fn state(pid: Int) -> Result(Option(String), Nil) {
  case read(pid) {
    Stat(stat) ->
      case string.trim_start(stat) {
        "" -> Error(Nil)
        trimmed -> Ok(Some(first_byte(trimmed)))
      }
    Absent -> Ok(None)
    NoProc ->
      case ps(["-o", "state=", "-p", int.to_string(pid)]) {
        Listed(output) ->
          case string.trim(output) {
            "" -> Error(Nil)
            trimmed -> Ok(Some(first_byte(trimmed)))
          }
        Unlisted -> Ok(None)
        Unanswered -> Error(Nil)
      }
    Unreadable -> Error(Nil)
  }
}

type Read {
  /// `/proc/<pid>/stat` after the command name.
  Stat(String)
  /// No such process in `/proc`.
  Absent
  /// No `/proc` here: ask `ps`.
  NoProc
  Unreadable
}

fn read(pid: Int) -> Read {
  case albedo_file.read_optional("/proc/" <> int.to_string(pid) <> "/stat") {
    // The command name in parentheses may itself hold spaces, ")", or bytes
    // that are not UTF-8, so the stat is split as bytes after its last ")".
    Ok(Some(bytes)) ->
      case split_bytes(bytes, <<")">>, [Global]) |> list.reverse {
        [after, _, ..] ->
          case bit_array.to_string(after) {
            Ok(after) -> Stat(after)
            Error(Nil) -> Unreadable
          }
        _ -> Unreadable
      }
    Ok(None) ->
      case albedo_file.is_directory("/proc/self") {
        True -> Absent
        False -> NoProc
      }
    Error(Nil) -> Unreadable
  }
}

fn fields(stat: String) -> List(String) {
  words(string.trim_start(stat))
}

fn words(text: String) -> List(String) {
  string.split(string.trim(text), " ") |> list.filter(fn(word) { word != "" })
}

fn stated(state: String, cpu: Option(Int)) -> Sample {
  use <- bool.guard(when: halted(first_byte(state)), return: Halted(cpu))
  Live(cpu)
}

fn halted(letter: String) -> Bool {
  letter == "T" || letter == "t" || letter == "Z"
}

fn first_byte(text: String) -> String {
  case bit_array.slice(<<text:utf8>>, 0, 1) |> result.try(bit_array.to_string) {
    Ok(letter) -> letter
    Error(Nil) -> ""
  }
}

type Listing {
  /// ps exited 0 with this output.
  Listed(String)
  /// ps listed no such process.
  Unlisted
  /// ps could not run or did not finish.
  Unanswered
}

fn ps(args: List(String)) -> Listing {
  case
    albedo_protect.attempt(fn() {
      open_port(SpawnExecutable("/bin/ps"), [
        Binary,
        ExitStatus,
        Hide,
        StderrToStdout,
        Args(args),
      ])
    })
  {
    Ok(port) -> ps_answer(port, <<>>)
    Error(_) -> Unanswered
  }
}

fn ps_answer(port: Port, output: BitArray) -> Listing {
  let selector =
    process.new_selector()
    |> process.select_record(tag: port, fields: 1, mapping: port_event)
  case process.selector_receive(selector, ps_wait_ms) {
    Ok(Data(bytes)) -> ps_answer(port, bit_array.append(output, bytes))
    Ok(Exited(0)) ->
      case bit_array.to_string(output) {
        Ok(text) -> Listed(text)
        Error(Nil) -> Unanswered
      }
    Ok(Exited(_)) -> Unlisted
    Ok(Other) -> ps_answer(port, output)
    Error(Nil) -> {
      let _closed = albedo_protect.attempt(fn() { port_close(port) })
      Unanswered
    }
  }
}

type Event {
  Data(BitArray)
  Exited(Int)
  Other
}

fn port_event(message: Dynamic) -> Event {
  let event = {
    use tag <- decode.field(0, atom.decoder())
    case atom.to_string(tag) {
      "data" ->
        decode.field(1, decode.bit_array, fn(b) { decode.success(Data(b)) })
      "exit_status" ->
        decode.field(1, decode.int, fn(s) { decode.success(Exited(s)) })
      _ -> decode.success(Other)
    }
  }
  decode.run(message, decode.at([1], event)) |> result.unwrap(Other)
}

type PortName {
  SpawnExecutable(String)
}

type Setting {
  Binary
  ExitStatus
  Hide
  StderrToStdout
  Args(List(String))
}

@external(erlang, "erlang", "open_port")
fn open_port(name: PortName, settings: List(Setting)) -> Port

@external(erlang, "erlang", "port_close")
fn port_close(port: Port) -> Bool

type SplitOption {
  Global
}

@external(erlang, "binary", "split")
fn split_bytes(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)
