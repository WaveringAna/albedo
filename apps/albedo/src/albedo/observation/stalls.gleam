//// Names the process behind a stall. The VM allows one system monitor. This
//// one reports long garbage collections, long schedules, very large heaps and
//// busy ports, local and distribution ones, at most `max_lines` lines per
//// window, then says how many it left out as the window closes. Its mailbox
//// is bounded: a burst is counted and dropped, never queued without limit.
////
//// A host that stops running the VM at all (an oversubscribed CI runner, a
//// suspended process, swapping) leaves no process running long, so the
//// monitor also wakes every `tick_ms` and reports a wake that came
//// `late_wake` or more after it was due. A slow store query beside such a line
//// waited on the host, not on the query.
////
//// `erlang:system_monitor` and the process and term inspection behind each
//// line have no Gleam library, so they are bound here directly.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_bytes/term
import albedo_bytes/text
import albedo_clock
import albedo_env/log
import albedo_process
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result

/// Above this many queued messages the monitor drops events instead of
/// reporting them.
const max_queue = 100

pub type Options {
  Options(
    /// Report collections longer than this, in milliseconds.
    long_gc: Int,
    /// Report schedules longer than this, in milliseconds.
    long_schedule: Int,
    /// Report heaps larger than this, in words.
    large_heap: Int,
    /// Report busy ports and busy distribution ports.
    busy_port: Bool,
    /// How often the monitor wakes to measure its own lateness, in
    /// milliseconds.
    tick_ms: Int,
    /// Report a wake this many milliseconds late or more.
    late_wake: Int,
    /// Monotonic milliseconds.
    now: fn() -> Int,
    max_lines: Int,
    window_ms: Int,
    /// Called with each line.
    report: fn(String) -> Nil,
    /// The monitor's registered name, `None` for none.
    name: Option(Atom),
  )
}

/// The daemon's monitor, registered as `albedo_stalls` and logging each line
/// as a warning.
pub fn defaults() -> Options {
  Options(
    long_gc: 250,
    long_schedule: 250,
    large_heap: 4 * 1024 * 1024,
    busy_port: True,
    tick_ms: 250,
    late_wake: 1000,
    now: albedo_clock.monotonic_ms,
    max_lines: 10,
    window_ms: 10_000,
    report: log.warning,
    name: Some(atom.create("albedo_stalls")),
  )
}

/// Start the monitor, or answer the registered one. Returns once the monitor
/// is installed, so nothing after it goes unwatched.
pub fn start(options: Options) -> Pid {
  let running = case options.name {
    Some(name) -> whereis(name)
    None -> Error(Nil)
  }
  case running {
    Ok(pid) -> pid
    Error(Nil) -> {
      let watching = process.new_subject()
      let pid = process.spawn_unlinked(fn() { init(watching, options) })
      case options.name {
        Some(name) -> {
          let _registered = register(name, pid)
          Nil
        }
        None -> Nil
      }
      process.new_selector()
      |> process.select(watching)
      |> process.selector_receive_forever
      pid
    }
  }
}

type Event {
  /// `{monitor, PidOrPort, Kind, Info}` from the VM.
  Stalled(Dynamic)
  /// The window that started at this time closed.
  Closed(Int)
  /// The monitor woke this many milliseconds after it was due.
  Late(Int)
}

type MonitorOption {
  LongGc(Int)
  LongSchedule(Int)
  LargeHeap(Int)
  BusyPort
  BusyDistPort
}

type Window {
  Window(since: Int, lines: Int, dropped: Int)
}

fn init(watching: process.Subject(Nil), options: Options) -> Nil {
  let settings = [
    LongGc(options.long_gc),
    LongSchedule(options.long_schedule),
    LargeHeap(options.large_heap),
    ..case options.busy_port {
      True -> [
        BusyPort,
        BusyDistPort,
      ]
      False -> []
    }
  ]
  let _previous = system_monitor(process.self(), settings)
  process.send(watching, Nil)
  let closed = process.new_subject()
  let events =
    process.new_selector()
    |> process.select_record(
      tag: atom.create("monitor"),
      fields: 3,
      mapping: Stalled,
    )
    |> process.select_map(closed, Closed)
  let now = options.now()
  loop(options, events, closed, Window(now, 0, 0), now + options.tick_ms)
}

/// `due` is when the next wake should come.
fn loop(
  options: Options,
  events: process.Selector(Event),
  closed: process.Subject(Int),
  window: Window,
  due: Int,
) -> Nil {
  let event = case
    process.selector_receive(events, int.max(0, due - options.now()))
  {
    Ok(event) -> event
    Error(Nil) -> Late(options.now() - due)
  }
  case event {
    Late(late) -> {
      let due = options.now() + options.tick_ms
      case late >= options.late_wake {
        True -> {
          metrics.count(metric.StallWake)
          metrics.observe_us(metric.StallLateness, late * 1000)
          report(
            options,
            events,
            closed,
            window,
            due,
            format(
              "stall: the monitor woke ~b ms late: neither the VM nor the host ran it",
              [
                term.to_dynamic(late),
              ],
            ),
          )
        }
        False -> loop(options, events, closed, window, due)
      }
    }
    Stalled(event) ->
      report(options, events, closed, window, due, describe(event))
    Closed(since) if since == window.since ->
      loop(
        options,
        events,
        closed,
        roll(options, since + options.window_ms, window),
        due,
      )
    Closed(_) -> loop(options, events, closed, window, due)
  }
}

/// Report `line` within the window's budget, or count it as left out.
fn report(
  options: Options,
  events: process.Selector(Event),
  closed: process.Subject(Int),
  window: Window,
  due: Int,
  line: String,
) -> Nil {
  let now = options.now()
  let window = roll(options, now, window)
  let overloaded = message_queue_len() > max_queue
  case window.lines < options.max_lines && !overloaded {
    True -> {
      options.report(line)
      loop(
        options,
        events,
        closed,
        Window(..window, lines: window.lines + 1),
        due,
      )
    }
    False -> {
      // Overload takes precedence when both limits apply.
      case overloaded {
        True -> metrics.count(metric.StallDropped)
        False -> metrics.count(metric.StallSuppressed)
      }
      // The first drop arms the window's close, which reports the count
      // even if no stall follows.
      case window.dropped {
        0 -> {
          let delay = int.max(0, window.since + options.window_ms - now)
          let _timer = process.send_after(closed, delay, window.since)
          Nil
        }
        _ -> Nil
      }
      loop(
        options,
        events,
        closed,
        Window(..window, dropped: window.dropped + 1),
        due,
      )
    }
  }
}

/// A new window reports what the last one left out.
fn roll(options: Options, now: Int, window: Window) -> Window {
  use <- bool.guard(
    when: now - window.since < options.window_ms,
    return: window,
  )
  case window.dropped > 0 {
    True ->
      options.report(
        format("stall: ~b more events left out", [
          term.to_dynamic(window.dropped),
        ]),
      )
    False -> Nil
  }
  Window(now, 0, 0)
}

fn describe(event: Dynamic) -> String {
  case decode.run(event, monitor_event()) {
    Error(_) -> "stall: unexpected monitor event"
    Ok(#(source, kind, info)) -> {
      let summary = observe_and_summarize(kind, info)
      case is_pid(source) {
        True ->
          format("stall: ~s ~s in ~s", [
            atom.to_dynamic(kind),
            term.to_dynamic(summary),
            term.to_dynamic(name(source)),
          ])
        False ->
          format("stall: ~s ~s on ~p", [
            atom.to_dynamic(kind),
            term.to_dynamic(summary),
            source,
          ])
      }
    }
  }
}

fn monitor_event() -> decode.Decoder(#(Dynamic, Atom, Dynamic)) {
  use source <- decode.field(1, decode.dynamic)
  use kind <- decode.field(2, atom.decoder())
  use info <- decode.field(3, decode.dynamic)
  decode.success(#(source, kind, info))
}

/// Count recognized events even when the report will be left out.
fn observe_and_summarize(kind: Atom, info: Dynamic) -> String {
  case atom.to_string(kind) {
    "long_gc" -> {
      metrics.count(metric.StallGc)
      format("~b ms", [property(info, Timeout)])
    }
    "long_schedule" -> {
      metrics.count(metric.StallSchedule)
      case is_list(info) {
        True ->
          format("~b ms", [property(info, Timeout)]) <> schedule_detail(info)
        False -> ""
      }
    }
    "large_heap" -> {
      metrics.count(metric.StallHeap)
      format("~b words", [property(info, HeapSize)])
    }
    "busy_port" | "busy_dist_port" -> {
      metrics.count(metric.StallPort)
      ""
    }
    _ -> ""
  }
}

/// Where a process was scheduled in and out, or which operation a port ran.
/// Only names and arities are printed, never a term the process holds.
fn schedule_detail(info: Dynamic) -> String {
  case decode.run(property(info, PortOp), atom.decoder()) {
    Ok(operation) -> format(" (port op ~0tp)", [atom.to_dynamic(operation)])
    Error(_) ->
      " (in at "
      <> location(property(info, In))
      <> ", out at "
      <> location(property(info, Out))
      <> ")"
  }
}

/// `module:function/arity`, or `unknown` where the VM reports `undefined`.
fn location(mfa: Dynamic) -> String {
  let parts = {
    use module <- decode.field(0, atom.decoder())
    use function <- decode.field(1, atom.decoder())
    use arity <- decode.field(2, decode.int)
    decode.success([
      atom.to_dynamic(module),
      atom.to_dynamic(function),
      term.to_dynamic(arity),
    ])
  }
  case decode.run(mfa, parts) {
    Ok(parts) -> format("~0tp:~0tp/~b", parts)
    Error(_) -> "unknown"
  }
}

fn property(info: Dynamic, key: StallProperty) -> Dynamic {
  get_value(key, info, term.to_dynamic(0))
}

/// The label a process gave itself, else its registered name or initial call.
fn name(pid: Dynamic) -> String {
  let undefined = atom.to_dynamic(atom.create("undefined"))
  let label = get_label(pid)
  case label == undefined {
    False -> format("~0p", [label])
    True -> {
      let info =
        process_info_items(pid, [
          RegisteredName,
          InitialCall,
        ])
      let identity = {
        use registered <- decode.field(0, decode.at([1], decode.dynamic))
        use initial <- decode.field(1, decode.at([1], decode.dynamic))
        decode.success(#(registered, initial))
      }
      case decode.run(info, identity) {
        Ok(#(registered, initial)) ->
          case registered == term.to_dynamic([]) {
            False -> format("~p", [registered])
            True -> format("~p", [initial])
          }
        Error(_) -> "an exited process"
      }
    }
  }
}

/// Erlang's own term formatting, which a stall line uses for pids, ports,
/// and process labels.
fn format(template: String, arguments: List(Dynamic)) -> String {
  text.to_string(io_lib_format(template, arguments)) |> result.unwrap("")
}

fn message_queue_len() -> Int {
  decode.run(self_info(MessageQueueLen), decode.at([1], decode.int))
  |> result.unwrap(0)
}

fn whereis(name: Atom) -> Result(Pid, Nil) {
  albedo_process.decode_pid(erlang_whereis(name))
}

fn self_info(item: ProcessInfoItem) -> Dynamic {
  process_info(term.to_dynamic(process.self()), item)
}

type StallProperty {
  Timeout
  HeapSize
  In
  Out
  PortOp
}

type ProcessInfoItem {
  MessageQueueLen
  RegisteredName
  InitialCall
}

@external(erlang, "erlang", "system_monitor")
fn system_monitor(monitor: Pid, settings: List(MonitorOption)) -> Dynamic

@external(erlang, "erlang", "whereis")
fn erlang_whereis(name: Atom) -> Dynamic

@external(erlang, "erlang", "register")
fn register(name: Atom, pid: Pid) -> Bool

@external(erlang, "erlang", "process_info")
fn process_info_items(pid: Dynamic, items: List(ProcessInfoItem)) -> Dynamic

@external(erlang, "erlang", "process_info")
fn process_info(pid: Dynamic, item: ProcessInfoItem) -> Dynamic

@external(erlang, "erlang", "is_pid")
fn is_pid(term: Dynamic) -> Bool

@external(erlang, "erlang", "is_list")
fn is_list(term: Dynamic) -> Bool

@external(erlang, "proc_lib", "get_label")
fn get_label(pid: Dynamic) -> Dynamic

@external(erlang, "proplists", "get_value")
fn get_value(key: StallProperty, list: Dynamic, default: Dynamic) -> Dynamic

@external(erlang, "io_lib", "format")
fn io_lib_format(template: String, arguments: List(Dynamic)) -> Dynamic
