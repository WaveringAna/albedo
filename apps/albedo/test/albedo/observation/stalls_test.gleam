//// The VM's one system monitor cannot be driven through the HTTP API: this
//// proves a stall names its labelled process, a long schedule says where it
//// ran, a late wake is reported, and a burst stays bounded.

import albedo/observation/stalls
import albedo_bytes/term
import albedo_clock
import albedo_process
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string

/// The VM's system monitor before a test, so it can be put back.
@external(erlang, "erlang", "system_monitor")
fn current_monitor() -> Dynamic

/// Puts back what `current_monitor` read: `undefined` or `{Pid, Options}`.
@external(erlang, "erlang", "system_monitor")
fn restore(previous: Dynamic) -> Dynamic

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

fn with_monitor(options: stalls.Options, body: fn(Pid) -> a) -> a {
  let previous = current_monitor()
  let monitor = stalls.start(options)
  albedo_protect.finally(fn() { body(monitor) }, fn() {
    process.kill(monitor)
    let _ = restore(previous)
    Nil
  })
}

/// The first line naming `needle`; other tests' processes are heard too.
fn await(lines: Subject(String), needle: String) -> String {
  let assert Ok(line) = process.receive(lines, 10_000) as "no stall reported"
  case string.contains(line, needle) {
    True -> line
    False -> await(lines, needle)
  }
}

pub fn names_the_process_with_a_large_heap_test() -> Nil {
  let lines = process.new_subject()
  // Only the fixture's heap passes this bound; long schedules and
  // collections and busy ports are off, and the budget is unbounded, so
  // other tests' events on a loaded machine cannot crowd the fixture out.
  let options =
    stalls.Options(
      ..stalls.defaults(),
      large_heap: 3_000_000,
      long_gc: 3_600_000,
      long_schedule: 3_600_000,
      busy_port: False,
      max_lines: 1_000_000,
      report: process.send(lines, _),
      name: None,
    )
  use _ <- with_monitor(options)
  let fixture =
    process.spawn_unlinked(fn() {
      albedo_process.label(atom.create("albedo_session"), "stalled-fixture")
      let big = list.repeat(0, 2_000_000)
      let _ = garbage_collect()
      let _ = list.length(big)
      // The monitor reads the label after the collection.
      process.sleep_forever()
    })
  let line =
    albedo_protect.finally(fn() { await(lines, "stalled-fixture") }, fn() {
      process.kill(fixture)
    })
  assert string.contains(line, "large_heap")
}

/// Encodes as the VM's `{monitor, Source, long_schedule, Info}`.
type Event {
  Monitor(Dynamic, Kind, List(Info))
}

type Kind {
  LongSchedule
}

type Info {
  Timeout(Int)
  In(Dynamic)
  Out(#(Atom, Atom, Int))
  PortOp(Atom)
}

@external(erlang, "erlang", "send")
fn send(monitor: Pid, event: Event) -> Event

@external(erlang, "erlang", "ports")
fn ports() -> List(Dynamic)

/// The VM reports `undefined` for a location it does not know, and a port's
/// operation in place of locations. The records are sent by hand because no
/// ordinary code runs unyielding for a known time.
pub fn a_long_schedule_says_where_it_ran_test() -> Nil {
  let lines = process.new_subject()
  let options =
    stalls.Options(
      ..stalls.defaults(),
      large_heap: 1_000_000_000,
      long_gc: 3_600_000,
      long_schedule: 3_600_000,
      busy_port: False,
      max_lines: 1_000_000,
      report: process.send(lines, _),
      name: None,
    )
  use monitor <- with_monitor(options)
  let undefined = atom.to_dynamic(atom.create("undefined"))
  let source = term.to_dynamic(process.self())
  let out = #(atom.create("gleam@list"), atom.create("map"), 2)
  let _ =
    send(
      monitor,
      Monitor(source, LongSchedule, [
        Timeout(33_749),
        In(undefined),
        Out(out),
      ]),
    )
  assert string.contains(
    await(lines, "33749 ms"),
    "(in at unknown, out at gleam@list:map/2)",
  )
  let assert [port, ..] = ports()
  let _ =
    send(
      monitor,
      Monitor(port, LongSchedule, [
        Timeout(33_750),
        PortOp(atom.create("proc_sig")),
      ]),
    )
  assert string.contains(await(lines, "33750 ms"), "(port op proc_sig)")
}

/// The lines a window reported, up to the one counting what it left out.
fn until_left_out(lines: Subject(String), count: Int) -> Int {
  let assert Ok(line) = process.receive(lines, 10_000)
    as "the window never closed"
  case string.contains(line, "left out") {
    True -> count
    False -> until_left_out(lines, count + 1)
  }
}

pub fn a_burst_is_limited_to_the_window_budget_test() -> Nil {
  let lines = process.new_subject()
  let options =
    stalls.Options(
      ..stalls.defaults(),
      large_heap: 10_000,
      window_ms: 1000,
      report: process.send(lines, _),
      name: None,
    )
  use _ <- with_monitor(options)
  list.each(list.repeat(Nil, 60), fn(_) {
    process.spawn_unlinked(fn() {
      let _ = list.length(list.repeat(0, 200_000))
      let _ = garbage_collect()
      Nil
    })
  })
  assert until_left_out(lines, 0) <= 10
}

@external(erlang, "atomics", "new")
fn new_atomics(arity: Int, options: List(Nil)) -> Dynamic

@external(erlang, "atomics", "add_get")
fn add_get(ref: Dynamic, index: Int, value: Int) -> Int

/// A host that stops running the VM leaves no process running long. The
/// clock jumps five seconds between two of the monitor's own readings, as it
/// does for a VM the host suspended, so whichever wake straddles the jump
/// reports how late it came. The jump is counted in the monitor's readings,
/// not timed from the test, so it always lands after the monitor first read
/// the clock.
pub fn a_wake_the_host_delayed_is_reported_test() -> Nil {
  let lines = process.new_subject()
  let readings = new_atomics(1, [])
  let options =
    stalls.Options(
      ..stalls.defaults(),
      large_heap: 1_000_000_000,
      long_gc: 3_600_000,
      long_schedule: 3_600_000,
      busy_port: False,
      tick_ms: 50,
      late_wake: 1000,
      now: fn() {
        let jump = case add_get(readings, 1, 1) > 4 {
          True -> 5000
          False -> 0
        }
        albedo_clock.monotonic_ms() + jump
      },
      max_lines: 1_000_000,
      report: process.send(lines, _),
      name: None,
    )
  use _ <- with_monitor(options)
  let line = await(lines, "woke")
  let assert Ok(#(_, rest)) = string.split_once(line, "woke ")
  let assert Ok(#(late, _)) = string.split_once(rest, " ms late")
  let assert Ok(late) = int.parse(late)
  assert late >= 4950
}
