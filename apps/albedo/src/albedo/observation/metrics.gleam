//// Turn stream observations for this daemon lifetime. Producers update
//// counters directly. A scrape reads the fixed arrays and live slots only.

import albedo_clock
import albedo_model as model
import albedo_process/atomic.{type Atomic}
import albedo_process/pinned
import albedo_process/within
import albedo_protect
import gleam/bool
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub opaque type Registry {
  Registry(
    started: Int,
    responses: Atomic,
    chat: Atomic,
    slots: Table,
    dropped: Atomic,
  )
}

pub opaque type Attempt {
  Attempt(
    registry: Registry,
    row: Row,
    counters: Atomic,
    began: Int,
    text: Atomic,
  )
}

const bounds_ms = [
  50,
  100,
  250,
  500,
  1000,
  2500,
  5000,
  10_000,
  30_000,
  60_000,
  120_000,
]

const starts = 1

// Two cells per result, without and with text.
const success = 2

const cancelled = 4

const failed = 6

const sum_us = 8

const buckets = 9

pub fn new() -> Registry {
  let size = buckets + list.length(bounds_ms)
  Registry(
    albedo_clock.system_seconds(),
    atomic.new(size),
    atomic.new(size),
    table(atom.create("albedo_metrics"), [Public]),
    atomic.new(1),
  )
}

fn current() -> pinned.Pinned(Registry) {
  pinned.new("albedo/observation/metrics")
}

/// Installed once by the daemon, before it accepts turns.
pub fn install(registry: Registry) -> Nil {
  pinned.put(current(), "registry", registry)
}

pub fn start(protocol: model.Protocol) -> Option(Attempt) {
  case pinned.get(current(), "registry") {
    Error(Nil) -> None
    Ok(registry) -> begin(registry, protocol)
  }
}

fn counters(registry: Registry, protocol: model.Protocol) -> Atomic {
  case protocol {
    model.Responses -> registry.responses
    model.ChatCompletions -> registry.chat
  }
}

pub fn begin(registry: Registry, protocol: model.Protocol) -> Option(Attempt) {
  let cells = counters(registry, protocol)
  atomic.add(cells, starts, 1)
  case claim(registry.slots, #(1, process.self(), protocol), 256) {
    None -> {
      atomic.add(registry.dropped, 1, 1)
      None
    }
    Some(row) ->
      Some(Attempt(
        registry,
        row,
        cells,
        albedo_clock.monotonic_us(),
        atomic.new(1),
      ))
  }
}

/// Called before the publication gate. A late event cannot open a closed call.
pub fn observe(attempt: Option(Attempt), event: model.Event) -> Nil {
  case attempt, event {
    Some(call), model.TextDelta(_, _, text) if text != "" -> {
      use <- bool.guard(!atomic.compare_exchange(call.text, 1, 0, 1), Nil)
      let elapsed = albedo_clock.monotonic_us() - call.began
      atomic.add(call.counters, sum_us, elapsed)
      atomic.add(call.counters, bucket(bounds_ms, elapsed, buckets), 1)
    }
    _, _ -> Nil
  }
}

fn bucket(bounds: List(Int), elapsed: Int, index: Int) -> Int {
  case bounds {
    [ms, ..rest] if elapsed > ms * 1000 -> bucket(rest, elapsed, index + 1)
    _ -> index
  }
}

pub fn finish(
  attempt: Option(Attempt),
  outcome: Result(a, model.Error),
) -> Nil {
  case attempt {
    None -> Nil
    Some(call) -> settle(call, outcome)
  }
}

fn settle(call: Attempt, outcome: Result(a, model.Error)) -> Nil {
  let index = case outcome {
    Ok(_) -> success
    Error(model.Cancelled) -> cancelled
    Error(_) -> failed
  }
  case atomic.compare_exchange(call.text, 1, 0, 2) {
    True -> {
      atomic.add(call.counters, index, 1)
      release(call.registry.slots, call.row)
    }
    False ->
      case atomic.compare_exchange(call.text, 1, 1, 2) {
        True -> {
          atomic.add(call.counters, index + 1, 1)
          release(call.registry.slots, call.row)
        }
        False -> Nil
      }
  }
}

// Slot zero admits one collector. The remaining slots track in-flight calls.
// A hard kill skips cleanup. Reclaim only the exact dead holder's row.
type Table

type TableOption {
  Public
}

type Row =
  #(Int, Pid, model.Protocol)

fn claim(slots: Table, row: Row, limit: Int) -> Option(Row) {
  use <- bool.guard(row.0 > limit, None)
  case lookup(slots, row.0) {
    [previous, ..] -> {
      let _live = live(slots, previous)
      Nil
    }
    [] -> Nil
  }
  case insert_new(slots, row) {
    True -> Some(row)
    False -> claim(slots, #(row.0 + 1, row.1, row.2), limit)
  }
}

fn live(slots: Table, row: Row) -> Bool {
  use <- bool.guard(process.is_alive(row.1), True)
  release(slots, row)
  False
}

fn release(slots: Table, row: Row) -> Nil {
  let _deleted = delete_object(slots, row)
  Nil
}

@external(erlang, "ets", "new")
fn table(name: Atom, options: List(TableOption)) -> Table

@external(erlang, "ets", "lookup")
fn lookup(slots: Table, key: Int) -> List(Row)

@external(erlang, "ets", "insert_new")
fn insert_new(slots: Table, row: Row) -> Bool

@external(erlang, "ets", "delete_object")
fn delete_object(slots: Table, row: Row) -> Bool

@external(erlang, "ets", "tab2list")
fn rows(slots: Table) -> List(Row)

pub fn collect(registry: Registry) -> Result(String, Nil) {
  case claim(registry.slots, #(0, process.self(), model.Responses), 0) {
    None -> Error(Nil)
    Some(row) ->
      albedo_protect.finally(
        fn() {
          use text <- result.try(within.run(250, fn() { render(registry) }))
          case string.code_unit_size(text) <= 8192 {
            True -> Ok(text)
            False -> Error(Nil)
          }
        },
        fn() { release(registry.slots, row) },
      )
  }
}

const attempts = "albedo_session_model_attempt_starts_total"

const outcomes = "albedo_session_model_attempt_outcomes_total"

const active = "albedo_session_model_attempts_in_flight"

const duration = "albedo_session_model_first_text_duration_seconds"

fn render(registry: Registry) -> String {
  let holders =
    rows(registry.slots)
    |> list.filter(fn(row) { row.0 > 0 && live(registry.slots, row) })
  let protocols = [model.Responses, model.ChatCompletions]
  string.concat([
    gauge(
      "albedo_metrics_start_timestamp_seconds",
      "Unix time of registry initialization.",
      registry.started,
    ),
    gauge(
      "albedo_metrics_collection_timestamp_seconds",
      "Unix time of this live collection.",
      albedo_clock.system_seconds(),
    ),
    header(
      "albedo_metrics_dropped_attempts_total",
      "counter",
      "Starts without tracking capacity.",
    ),
    sample(
      "albedo_metrics_dropped_attempts_total",
      "",
      atomic.get(registry.dropped, 1),
    ),
    header(attempts, "counter", "Turn stream calls started."),
    list.map(protocols, fn(p) {
      sample(attempts, labels(p, ""), atomic.get(counters(registry, p), starts))
    })
      |> string.concat,
    header(active, "gauge", "Tracked Turn stream calls with live owners."),
    list.map(protocols, fn(p) {
      sample(active, labels(p, ""), list.count(holders, fn(row) { row.2 == p }))
    })
      |> string.concat,
    header(
      outcomes,
      "counter",
      "Observed Turn stream results by presence of text.",
    ),
    list.map(protocols, fn(p) {
      list.flat_map(
        [#("success", success), #("cancelled", cancelled), #("error", failed)],
        fn(pair) {
          let label = ",outcome=\"" <> pair.0 <> "\",text=\""
          let cells = counters(registry, p)
          [
            sample(
              outcomes,
              labels(p, label <> "false\""),
              atomic.get(cells, pair.1),
            ),
            sample(
              outcomes,
              labels(p, label <> "true\""),
              atomic.get(cells, pair.1 + 1),
            ),
          ]
        },
      )
      |> string.concat
    })
      |> string.concat,
    header(
      duration,
      "histogram",
      "Seconds to first nonempty text received at the Turn model loop.",
    ),
    list.map(protocols, fn(p) { histogram(counters(registry, p), p) })
      |> string.concat,
  ])
}

fn labels(protocol: model.Protocol, extra: String) -> String {
  "{api_protocol=\"" <> model.protocol_name(protocol) <> "\"" <> extra <> "}"
}

fn gauge(name: String, help: String, value: Int) -> String {
  header(name, "gauge", help) <> sample(name, "", value)
}

fn header(name: String, kind: String, help: String) -> String {
  "# HELP " <> name <> " " <> help <> "\n# TYPE " <> name <> " " <> kind <> "\n"
}

fn sample(name: String, labels: String, value: Int) -> String {
  name <> labels <> " " <> int.to_string(value) <> "\n"
}

// Store disjoint buckets. Read each once so even a concurrent observation
// cannot make the cumulative counts decrease or disagree with +Inf.
fn histogram(cells: Atomic, protocol: model.Protocol) -> String {
  let bounds =
    list.map(bounds_ms, fn(ms) { float.to_string(int.to_float(ms) /. 1000.0) })
    |> list.append(["+Inf"])
  let #(_, count, lines) =
    list.fold(bounds, #(buckets, 0, ""), fn(acc, bound) {
      let total = acc.1 + atomic.get(cells, acc.0)
      let line =
        sample(
          duration <> "_bucket",
          labels(protocol, ",le=\"" <> bound <> "\""),
          total,
        )
      #(acc.0 + 1, total, acc.2 <> line)
    })
  let sum = int.to_float(atomic.get(cells, sum_us)) /. 1_000_000.0
  lines
  <> sample(duration <> "_count", labels(protocol, ""), count)
  <> duration
  <> "_sum"
  <> labels(protocol, "")
  <> " "
  <> float.to_string(sum)
  <> "\n"
}
