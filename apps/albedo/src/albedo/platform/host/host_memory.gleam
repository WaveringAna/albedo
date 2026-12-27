//// Host memory as the maintenance sweep and kernel boots see it: physical
//// memory, kernel resident sizes, the kernel pressure flag, and idle heap
//// collection.

import albedo_env
import albedo_file
import albedo_ports
import albedo_ports/subprocess
import albedo_process/atomic.{type Atomic}
import albedo_process/pinned
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

/// Megabytes of physical memory, or 0 when it cannot be read.
pub fn physical_memory_mb() -> Int {
  case albedo_env.os_type() {
    albedo_env.Unix("linux") ->
      case albedo_file.read("/proc/meminfo") {
        Ok(info) ->
          case
            run_regex(info, "MemTotal:\\s+(\\d+) kB", [
              Capture(AllButFirst, Binary),
            ])
            |> decode.run(decode.at([1], decode.list(decode.string)))
          {
            Ok([kilobytes]) ->
              case int.parse(kilobytes) {
                Ok(kilobytes) -> kilobytes / 1024
                Error(Nil) -> 0
              }
            _ -> 0
          }
        Error(_) -> 0
      }
    albedo_env.Unix("darwin") -> darwin_memory_mb()
    _ -> 0
  }
}

fn darwin_memory_mb() -> Int {
  let sysctl =
    albedo_ports.find_executable("sysctl")
    |> result.unwrap("/usr/sbin/sysctl")
  case subprocess.execute(sysctl, ["-n", "hw.memsize"], None, Some(5000)) {
    #(0, output) ->
      case leading_integer(output) {
        Ok(bytes) -> bytes / { 1024 * 1024 }
        Error(Nil) -> 0
      }
    #(_, _) -> 0
  }
}

/// The integer at the start of `text`, as `string:to_integer/1` reads it.
fn leading_integer(text: String) -> Result(Int, Nil) {
  let #(sign, digits) = case string.pop_grapheme(text) {
    Ok(#("-", rest)) -> #("-", rest)
    Ok(#("+", rest)) -> #("", rest)
    _ -> #("", text)
  }
  let number =
    digits
    |> string.to_graphemes
    |> list.take_while(fn(character) {
      string.contains("0123456789", character)
    })
    |> string.concat
  case number {
    "" -> Error(Nil)
    _ -> int.parse(sign <> number)
  }
}

// ---- kernel pressure ---------------------------------------------------------

// Whether live kernels are near the kernel memory budget. The maintenance
// sweep measures them and sets the flag, and the average footprint it saw.
// Between sweeps `live_kernel_pressure` also counts what `live` kernels at
// that average come to. Read without a call.
const pressed_cell = 1

const budget_cell = 2

const average_cell = 3

type Cells =
  Atomic

fn pressure_pin() -> pinned.Pinned(Cells) {
  pinned.new("albedo/platform/host/host_memory")
}

fn cells() -> Cells {
  case pinned.get(pressure_pin(), "kernel_pressure") {
    Ok(cells) -> cells
    Error(Nil) -> {
      let cells = atomic.new(3)
      atomic.put(cells, average_cell, 30 * 1024)
      pinned.put(pressure_pin(), "kernel_pressure", cells)
      cells
    }
  }
}

/// Whether the last sweep found live kernels near the budget.
pub fn kernel_pressure() -> Bool {
  atomic.get(cells(), pressed_cell) == 1
}

/// Whether `live` kernels at the last measured average would come near the
/// budget, or the sweep already found them there. No budget is pressure.
pub fn live_kernel_pressure(live: Int) -> Bool {
  let cells = cells()
  let budget = atomic.get(cells, budget_cell)
  atomic.get(cells, pressed_cell) == 1
  || budget == 0
  || live * atomic.get(cells, average_cell) * 10 > budget * 9
}

pub fn set_kernel_pressure(pressed: Bool) -> Nil {
  atomic.put(cells(), pressed_cell, case pressed {
    True -> 1
    False -> 0
  })
}

pub fn set_kernel_budget(kilobytes: Int) -> Nil {
  atomic.put(cells(), budget_cell, kilobytes)
}

/// Record the average kernel footprint. A non-positive average is ignored.
pub fn set_kernel_average(kilobytes: Int) -> Nil {
  use <- bool.guard(when: kilobytes <= 0, return: Nil)
  atomic.put(cells(), average_cell, kilobytes)
}

// ---- processes ------------------------------------------------------------------

/// Collect every waiting process whose heap has grown past 1 MB. A long-lived
/// actor keeps the heap a busy moment grew to until it fills again. A full
/// collection shrinks it to what it holds, so the allocator can give the rest
/// back. Run from the maintenance sweep, never from an actor's own loop.
pub fn collect_idle() -> Nil {
  let word = word_size(Wordsize)
  let items = [
    Status,
    MessageQueueLen,
    TotalHeapSize,
  ]
  list.each(processes(), fn(pid) {
    case decode.run(process_info(pid, items), idle_heap()) {
      Ok(words) if words * word > 1_048_576 -> {
        let _collected = garbage_collect(pid)
        Nil
      }
      _ -> Nil
    }
  })
}

/// The heap words of a waiting process with an empty mailbox, from
/// `[{status, waiting}, {message_queue_len, 0}, {total_heap_size, Words}]`.
fn idle_heap() -> decode.Decoder(Int) {
  use status <- decode.field(0, decode.at([1], atom.decoder()))
  use queue <- decode.field(1, decode.at([1], decode.int))
  use words <- decode.field(2, decode.at([1], decode.int))
  case atom.to_string(status), queue {
    "waiting", 0 -> decode.success(words)
    _, _ -> decode.failure(0, "idle process")
  }
}

/// Resident memory of live kernels, in kibibytes. One `ps` per sweep, never
/// per session. A pid `ps` does not report is absent from the result.
pub fn rss(pids: List(Int)) -> List(#(Int, Int)) {
  case pids, albedo_ports.find_executable("ps") {
    [], _ -> []
    _, Error(Nil) -> []
    _, Ok(ps) -> {
      let listed = pids |> list.map(int.to_string) |> string.join(",")
      let port =
        albedo_ports.open(ps, [
          albedo_ports.Args(["-o", "pid=,rss=", "-p", listed]),
          albedo_ports.Binary,
          albedo_ports.ExitStatus,
          albedo_ports.StderrToStdout,
          albedo_ports.Hide,
        ])
      case albedo_ports.collect(port, 5000) {
        Ok(#(_, output)) -> parse_rss(output)
        Error(Nil) -> []
      }
    }
  }
}

fn parse_rss(output: BitArray) -> List(#(Int, Int)) {
  split_bytes(output, <<"\n">>, [Global, TrimAll])
  |> list.filter_map(fn(line) {
    case
      split_bytes(trim(line), <<" ">>, [
        Global,
        TrimAll,
      ])
    {
      [pid, kilobytes] ->
        case binary_to_integer(pid), binary_to_integer(kilobytes) {
          Ok(pid), Ok(kilobytes) -> Ok(#(pid, kilobytes))
          _, _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn binary_to_integer(bytes: BitArray) -> Result(Int, Nil) {
  bit_array.to_string(bytes) |> result.try(int.parse)
}

/// `re:run` options, spelled as the Erlang terms they encode.
type RegexOption {
  Capture(Captured, CaptureType)
}

type Captured {
  AllButFirst
}

type CaptureType {
  Binary
}

type ProcessInfoItem {
  Status
  MessageQueueLen
  TotalHeapSize
}

type SystemInfoItem {
  Wordsize
}

type SplitOption {
  Global
  TrimAll
}

@external(erlang, "re", "run")
fn run_regex(
  subject: BitArray,
  pattern: String,
  options: List(RegexOption),
) -> Dynamic

@external(erlang, "erlang", "processes")
fn processes() -> List(Pid)

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, items: List(ProcessInfoItem)) -> Dynamic

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect(pid: Pid) -> Bool

@external(erlang, "erlang", "system_info")
fn word_size(item: SystemInfoItem) -> Int

@external(erlang, "binary", "split")
fn split_bytes(
  bytes: BitArray,
  pattern: BitArray,
  options: List(SplitOption),
) -> List(BitArray)

@external(erlang, "string", "trim")
fn trim(line: BitArray) -> BitArray
