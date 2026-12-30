//// Count idle kernels as available memory before dividing the pool. Otherwise
//// keeping a kernel shrinks its own budget at the next sweep.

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
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

@internal
pub fn kernel_budget_kb(available: Int, idle: Int) -> Int {
  int.max(256 * 1024, { available + idle } / 8)
}

pub fn refresh_kernel_budget(fixed: Option(Int), idle: Int) -> Int {
  let budget =
    option.lazy_unwrap(fixed, fn() { kernel_budget_kb(available_kb(), idle) })
  set_kernel_budget(budget)
  budget
}

pub fn set_kernel_budget(kilobytes: Int) -> Nil {
  atomic.put(cells(), budget_cell, kilobytes)
}

fn available_kb() -> Int {
  case albedo_env.os_type() {
    albedo_env.Unix("linux") -> linux_available_kb(read)
    albedo_env.Unix("darwin") -> {
      let vm_stat =
        albedo_ports.find_executable("vm_stat")
        |> result.unwrap("/usr/bin/vm_stat")
      case subprocess.execute(vm_stat, [], None, Some(5000)) {
        #(0, output) -> darwin_available_kb(output)
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
  |> result.unwrap(0)
}

fn read(path: String) -> Result(String, Nil) {
  albedo_file.read(path) |> result.try(bit_array.to_string)
}

@internal
pub fn darwin_available_kb(stats: String) -> Result(Int, Nil) {
  use page <- result.try(number(stats, "page size of"))
  use free <- result.try(number(stats, "Pages free:"))
  use inactive <- result.try(number(stats, "Pages inactive:"))
  use speculative <- result.try(number(stats, "Pages speculative:"))
  Ok({ free + inactive + speculative } * page / 1024)
}

fn number(text: String, field: String) -> Result(Int, Nil) {
  let pattern = field <> "\\s+(\\d+)"
  case
    run_regex(<<text:utf8>>, pattern, [Capture(AllButFirst, Binary)])
    |> decode.run(decode.at([1], decode.list(decode.string)))
  {
    Ok([value]) -> int.parse(value)
    _ -> Error(Nil)
  }
}

const cgroup_root = "/sys/fs/cgroup"

@internal
pub fn linux_available_kb(
  read: fn(String) -> Result(String, Nil),
) -> Result(Int, Nil) {
  use info <- result.try(read("/proc/meminfo"))
  use available <- result.try(number(info, "MemAvailable:"))
  let group =
    read("/proc/self/cgroup")
    |> result.unwrap("")
    |> string.split("\n")
    |> list.find_map(fn(line) {
      case line {
        "0::/" <> path -> Ok(path)
        _ -> Error(Nil)
      }
    })
    |> result.unwrap("")
  let directory = case
    group == "" || list.contains(string.split(group, "/"), "..")
  {
    True -> cgroup_root
    False -> cgroup_root <> "/" <> group
  }
  Ok(cgroup_limit(read, directory, available))
}

fn clean_cache(stats: String) -> Result(Int, Nil) {
  use inactive <- result.try(number(stats, "inactive_file"))
  use dirty <- result.try(number(stats, "file_dirty"))
  use writing <- result.try(number(stats, "file_writeback"))
  Ok(int.max(0, inactive - dirty - writing))
}

// A parent can cap a service whose own memory.max says max.
fn cgroup_limit(
  read: fn(String) -> Result(String, Nil),
  directory: String,
  available: Int,
) -> Int {
  let bytes = fn(name) {
    read(albedo_file.join(directory, name))
    |> result.try(fn(value) { int.parse(string.trim(value)) })
  }
  let remaining =
    {
      use limit <- result.try(bytes("memory.max"))
      use used <- result.map(bytes("memory.current"))
      let clean =
        read(albedo_file.join(directory, "memory.stat"))
        |> result.try(clean_cache)
        |> result.unwrap(0)
      int.clamp({ limit - used + clean } / 1024, 0, available)
    }
    |> result.unwrap(available)
  case directory == cgroup_root {
    True -> remaining
    False -> cgroup_limit(read, albedo_file.dirname(directory), remaining)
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
