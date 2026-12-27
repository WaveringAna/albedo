//// Process-local counters and monotonic durations. Producers never queue
//// messages. Scrapes read the fixed catalog and bounded live slots only.

import albedo/telemetry/delivery_receipts
import albedo/telemetry/followup
import albedo/telemetry/histogram.{type Histogram}
import albedo/telemetry/metric.{type Counter, type Duration}
import albedo/telemetry/request_totals
import albedo_clock
import albedo_model as model
import albedo_process/atomic.{type Atomic}
import albedo_process/pinned
import albedo_process/within
import albedo_protect
import albedo_sdk/observation as sdk
import albedo_sqlite/checkpoint as wal
import gleam/bool
import gleam/dict.{type Dict}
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
    responses: Streams,
    chat: Streams,
    slots: Table,
    dropped: Atomic,
    counts: Dict(Counter, Atomic),
    timings: Dict(Duration, Histogram),
    gauges: Dict(metric.Gauge, Atomic),
    requests: request_totals.Totals,
    delivery: Delivery,
    writer: Option(Pid),
    dispatched: Atomic,
  )
}

type Streams {
  Streams(
    events: Atomic,
    first_text: Histogram,
    first_head: Histogram,
    total: Histogram,
  )
}

pub opaque type Attempt {
  Attempt(slots: Table, row: Row, streams: Streams, began: Int, flags: Atomic)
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
  300_000,
  600_000,
]

const starts = 1

// Two cells per result, without and with text.
const success = 2

const cancelled = 4

const failed = 6

const reclaimed = 8

fn streams() -> Streams {
  Streams(
    atomic.new(reclaimed),
    histogram.new(bounds_ms),
    histogram.new(bounds_ms),
    histogram.new(bounds_ms),
  )
}

fn cells(families: List(metric.Family(a))) -> Dict(a, Atomic) {
  list.flat_map(families, fn(family) {
    list.map(family.series, fn(series) { #(series.0, atomic.new_unsigned(1)) })
  })
  |> dict.from_list
}

pub fn new() -> Registry {
  let timings =
    list.map(metric.timings, fn(timing) {
      #(timing.phase, histogram.new(timing.bounds_ms))
    })
  Registry(
    albedo_clock.system_seconds(),
    streams(),
    streams(),
    table(atom.create("albedo_metrics"), [Public]),
    atomic.new(1),
    cells(metric.families),
    dict.from_list(timings),
    cells(metric.gauges),
    request_totals.new(),
    Delivery(followup.new(), delivery_receipts.new()),
    None,
    atomic.new(1),
  )
}

fn current() -> pinned.Pinned(Registry) {
  pinned.new("albedo/telemetry/metrics")
}

/// Installed once by the daemon, before it accepts turns.
pub fn install(registry: Registry) -> Nil {
  pinned.put(current(), "registry", registry)
  sdk.install(count_sdk, sample_sdk, checkpoint, writer_clock(
    registry.writer,
    registry.dispatched,
    _,
  ))
}

/// The observer covers every SDK store. Only the daemon ledger drives these
/// gauges. A dead owner cannot leave a permanent in-progress observation.
pub fn with_writer(registry: Registry, owner: Pid) -> Registry {
  Registry(..registry, writer: Some(owner))
}

fn writer_clock(owner: Option(Pid), clock: Atomic, at: Option(Int)) -> Nil {
  use <- bool.guard(owner != Some(process.self()), Nil)
  // BEAM monotonic time can be negative. Reserve zero exclusively for idle.
  atomic.put(clock, 1, case at {
    None -> 0
    Some(started) if started >= 0 -> started + 1
    Some(started) -> started
  })
}

fn flag(value: Bool) -> Int {
  use <- bool.guard(value, 1)
  0
}

fn writer_sample(registry: Registry) -> String {
  let dispatched = atomic.get(registry.dispatched, 1)
  let alive = case registry.writer {
    None -> False
    Some(owner) -> process.is_alive(owner)
  }
  let active = alive && dispatched != 0
  let elapsed = case active {
    False -> 0
    True if dispatched > 0 ->
      int.max(0, albedo_clock.monotonic_us() - dispatched + 1)
    True -> int.max(0, albedo_clock.monotonic_us() - dispatched)
  }
  let age = "albedo_store_writer_active_age_seconds"
  string.concat([
    gauge(
      "albedo_store_writer_alive",
      "Main ledger writer process was alive at collection.",
      flag(alive),
    ),
    gauge(
      "albedo_store_writer_active",
      "Main ledger writer was handling a batch at collection.",
      flag(active),
    ),
    header(
      age,
      "gauge",
      "Seconds since current batch dispatch, zero when inactive.",
    ),
    age <> " " <> float.to_string(int.to_float(elapsed) /. 1_000_000.0) <> "\n",
  ])
}

fn count_sdk(event: sdk.Counter) -> Nil {
  count(case event {
    sdk.StoreBatchCommitted -> metric.StoreBatchCommitted
    sdk.StoreBatchFallback -> metric.StoreBatchFallback
    sdk.RotationRateLimited -> metric.RotationRateLimited
    sdk.RotationCredentialRejected -> metric.RotationCredentialRejected
    sdk.RotationHop -> metric.RotationHop
    sdk.RotationWait -> metric.RotationWait
    sdk.RotationExhausted -> metric.RotationExhausted
    sdk.CountSkipped -> metric.CountSkipped
    sdk.CountAnswered -> metric.CountAnswered
    sdk.CountRefused -> metric.CountRefused
    sdk.CountInvalid -> metric.CountInvalid
    sdk.CountTransportError -> metric.CountTransportError
  })
}

fn sample_sdk(phase: sdk.Duration, microseconds: Int) -> Nil {
  observe_us(
    case phase {
      sdk.WriterWait -> metric.WriterWait
      sdk.WriterCallback -> metric.WriterCallback
      sdk.BatchCommit -> metric.BatchCommit
      sdk.ReaderWait -> metric.ReaderWait
      sdk.CaptureWait -> metric.CaptureWait
      sdk.CountExchange -> metric.CountExchange
    },
    microseconds,
  )
}

fn checkpoint(result: wal.Backfill, microseconds: Int) -> Nil {
  observe_us(metric.Checkpoint, microseconds)
  case result {
    wal.Full(frames) -> checkpoint_frames(metric.CheckpointFull, frames, 0)
    wal.Partial(frames, written) ->
      checkpoint_frames(metric.CheckpointPartial, frames, frames - written)
    wal.Unknown -> {
      count(metric.CheckpointUnknown)
      set(metric.CheckpointTimestamp, 0)
    }
    wal.Failed -> {
      count(metric.CheckpointFailed)
      set(metric.CheckpointTimestamp, 0)
    }
  }
}

fn checkpoint_frames(event: Counter, frames: Int, remaining: Int) -> Nil {
  count(event)
  set(metric.CheckpointFrames, frames)
  set(metric.CheckpointRemaining, remaining)
  set(metric.CheckpointTimestamp, albedo_clock.system_seconds())
}

/// Publish a nonnegative gauge from the owning process. Collection never
/// contacts that process. Sample times distinguish absent and stale readings.
pub fn set(key: metric.Gauge, value: Int) -> Nil {
  case
    pinned.get(current(), "registry")
    |> result.try(fn(r) { dict.get(r.gauges, key) })
  {
    Ok(cell) if value >= 0 && value <= 9_223_372_036_854_775_807 ->
      atomic.put(cell, 1, value)
    _ -> Nil
  }
}

/// The key can select only an existing request kind. No producer data is
/// retained. Record once on return, outside grouped writer retries.
pub fn request(kind: String, saved: Bool, usage: Option(model.Usage)) -> Nil {
  case pinned.get(current(), "registry") {
    Ok(registry) -> request_totals.record(registry.requests, kind, saved, usage)
    Error(Nil) -> Nil
  }
}

pub type Delivery {
  Delivery(pending: followup.Table, late: delivery_receipts.Table)
}

pub fn delivery() -> Option(Delivery) {
  case pinned.get(current(), "registry") {
    Ok(registry) -> Some(registry.delivery)
    Error(Nil) -> None
  }
}

pub fn enabled() -> Bool {
  result.is_ok(pinned.get(current(), "registry"))
}

pub fn count(event: Counter) -> Nil {
  add(event, 1)
}

/// Add an already validated, bounded batch without a loop per observation.
pub fn add(event: Counter, amount: Int) -> Nil {
  use <- bool.guard(amount <= 0, Nil)
  case
    pinned.get(current(), "registry")
    |> result.try(fn(r) { dict.get(r.counts, event) })
  {
    Ok(cell) -> atomic.add(cell, 1, amount)
    Error(Nil) -> Nil
  }
}

/// Avoid even reading the clock when the listener is disabled.
pub fn timer() -> Option(Int) {
  case pinned.get(current(), "registry") {
    Error(Nil) -> None
    Ok(_) -> Some(albedo_clock.monotonic_us())
  }
}

pub fn observe_us(phase: Duration, elapsed_us: Int) -> Nil {
  case
    pinned.get(current(), "registry")
    |> result.try(fn(r) { dict.get(r.timings, phase) })
  {
    Ok(duration) -> histogram.observe(duration, elapsed_us)
    Error(Nil) -> Nil
  }
}

pub fn elapsed(phase: Duration, started: Option(Int)) -> Nil {
  case started {
    None -> Nil
    Some(at) -> observe_us(phase, albedo_clock.monotonic_us() - at)
  }
}

/// Only returning calls are observed. Results, including errors, pass through.
pub fn time(phase: Duration, run: fn() -> a) -> a {
  let start = timer()
  let answer = run()
  elapsed(phase, start)
  answer
}

pub fn start(protocol: model.Protocol) -> Option(Attempt) {
  case pinned.get(current(), "registry") {
    Error(Nil) -> None
    Ok(registry) -> begin(registry, protocol)
  }
}

fn counters(registry: Registry, protocol: model.Protocol) -> Streams {
  case protocol {
    model.Responses -> registry.responses
    model.ChatCompletions -> registry.chat
  }
}

pub fn protocol(attempt: Attempt) -> model.Protocol {
  attempt.row.2
}

pub fn begin(registry: Registry, protocol: model.Protocol) -> Option(Attempt) {
  let cells = counters(registry, protocol)
  atomic.add(cells.events, starts, 1)
  case claim(registry, #(1, process.self(), protocol), 256) {
    None -> {
      atomic.add(registry.dropped, 1, 1)
      None
    }
    Some(row) ->
      Some(Attempt(
        registry.slots,
        row,
        cells,
        albedo_clock.monotonic_us(),
        atomic.new(1),
      ))
  }
}

// A single word orders the two independent first events and the terminal
// result. A losing writer can retry at most once per other transition.
const saw_text = 1

const saw_head = 2

const closed = 4

fn mark(call: Attempt, bit: Int) -> Option(Int) {
  let flags = atomic.get(call.flags, 1)
  case flags >= closed || int.bitwise_and(flags, bit) != 0 {
    True -> None
    False ->
      case atomic.compare_exchange(call.flags, 1, flags, flags + bit) {
        True -> Some(flags)
        False -> mark(call, bit)
      }
  }
}

/// Receipt at the model loop, before publication. A head may be a refusal.
pub fn observe(attempt: Option(Attempt), event: model.Event) -> Nil {
  case attempt, event {
    Some(call), model.TextDelta(_, _, text) if text != "" ->
      first(call, saw_text, call.streams.first_text)
    Some(call), model.Responded(_) ->
      first(call, saw_head, call.streams.first_head)
    _, _ -> Nil
  }
}

fn first(call: Attempt, bit: Int, target: Histogram) -> Nil {
  case mark(call, bit) {
    Some(_) ->
      histogram.observe(target, albedo_clock.monotonic_us() - call.began)
    None -> Nil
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
  case mark(call, closed) {
    None -> Nil
    Some(flags) -> {
      let offset = int.bitwise_and(flags, saw_text)
      histogram.observe(
        call.streams.total,
        albedo_clock.monotonic_us() - call.began,
      )
      atomic.add(call.streams.events, index + offset, 1)
      release(call.slots, call.row)
    }
  }
}

// Nonpositive slots guard collection. Positive slots track in-flight calls.
// A hard kill skips cleanup. Reclaim only the exact dead holder's row.
type Table

type TableOption {
  Public
}

type Row =
  #(Int, Pid, model.Protocol)

fn claim(registry: Registry, row: Row, limit: Int) -> Option(Row) {
  let slots = registry.slots
  use <- bool.guard(row.0 > limit, None)
  case lookup(slots, row.0) {
    [previous, ..] -> {
      let _live = live(registry, previous)
      Nil
    }
    [] -> Nil
  }
  case insert_new(slots, row) {
    True -> Some(row)
    False -> claim(registry, #(row.0 + 1, row.1, row.2), limit)
  }
}

fn live(registry: Registry, row: Row) -> Bool {
  use <- bool.guard(process.is_alive(row.1), True)
  // A concurrent claim or collection can see the same dead row. Only the
  // exact deletion wins. Do not count either of the collection guards.
  let removed = select_delete(registry.slots, [#(row, [], [True])])
  case row.0 > 0 && removed == 1 {
    True -> atomic.add(counters(registry, row.2).events, reclaimed, 1)
    False -> Nil
  }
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

@external(erlang, "ets", "select_delete")
fn select_delete(slots: Table, spec: List(#(Row, List(Nil), List(Bool)))) -> Int

@external(erlang, "ets", "tab2list")
fn rows(slots: Table) -> List(Row)

pub fn collect(registry: Registry) -> Result(String, Nil) {
  // Refuse contention before spawning. The unlinked deadline helper can outlive
  // a killed HTTP caller, so it also holds its own slot while rendering.
  use <- exclusive(registry, 0)
  use text <- result.try(
    within.run(250, fn() {
      use <- exclusive(registry, -1)
      render(registry)
    })
    |> result.flatten,
  )
  case string.code_unit_size(text) <= max_bytes {
    True -> Ok(text)
    False -> Error(Nil)
  }
}

fn exclusive(
  registry: Registry,
  key: Int,
  run: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  case claim(registry, #(key, process.self(), model.Responses), key) {
    None -> Error(Nil)
    Some(row) ->
      albedo_protect.finally(run, fn() { release(registry.slots, row) })
  }
}

const reclaims = "albedo_metrics_reclaimed_attempts_total"

const attempts = "albedo_session_model_attempt_starts_total"

const outcomes = "albedo_session_model_attempt_outcomes_total"

const active = "albedo_session_model_attempts_in_flight"

// At most one collection, one bounded response. The capacity test prices
// every emitted sample with a full-width value, not just a cold registry.
pub const max_bytes = 114_688

fn render(registry: Registry) -> Result(String, Nil) {
  use counts <- result.try(
    list.try_map(metric.families, render_family(registry.counts, "counter", _)),
  )
  use gauges <- result.try(
    list.try_map(metric.gauges, render_family(registry.gauges, "gauge", _)),
  )
  use timings <- result.try(
    list.try_map(metric.timings, fn(timing) {
      use duration <- result.map(dict.get(registry.timings, timing.phase))
      header(timing.name, "histogram", timing.help)
      <> histogram.render(duration, timing.name, "")
    }),
  )
  use requests <- result.try(
    list.try_map(request_totals.families, render_requests(registry.requests, _)),
  )
  let holders =
    rows(registry.slots)
    |> list.filter(fn(row) { row.0 > 0 && live(registry, row) })
  let protocols = [model.Responses, model.ChatCompletions]
  Ok(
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
      writer_sample(registry),
      header(
        reclaims,
        "counter",
        "Tracked attempt slots reclaimed after owner death, not stream outcomes.",
      ),
      list.map(protocols, fn(p) {
        sample(
          reclaims,
          labels(p, ""),
          atomic.get(counters(registry, p).events, reclaimed),
        )
      })
        |> string.concat,
      header(attempts, "counter", "Turn stream calls started."),
      list.map(protocols, fn(p) {
        sample(
          attempts,
          labels(p, ""),
          atomic.get(counters(registry, p).events, starts),
        )
      })
        |> string.concat,
      header(active, "gauge", "Tracked Turn stream calls with live owners."),
      list.map(protocols, fn(p) {
        sample(
          active,
          labels(p, ""),
          list.count(holders, fn(row) { row.2 == p }),
        )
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
            let cells = counters(registry, p).events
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
      stream_durations(
        registry,
        "albedo_session_model_first_text_duration_seconds",
        "Seconds to first nonempty text received at the Turn model loop.",
        fn(s) { s.first_text },
      ),
      stream_durations(
        registry,
        "albedo_session_model_first_head_duration_seconds",
        "Seconds to first Responded event at the Turn model loop.",
        fn(s) { s.first_head },
      ),
      stream_durations(
        registry,
        "albedo_session_model_attempt_duration_seconds",
        "Seconds to observed Turn stream result.",
        fn(s) { s.total },
      ),
      string.concat(counts),
      string.concat(gauges),
      string.concat(requests),
      string.concat(timings),
    ]),
  )
}

fn render_requests(
  totals: request_totals.Totals,
  family: request_totals.Family,
) -> Result(String, Nil) {
  use lines <- result.map(
    list.try_map(request_totals.kinds, fn(kind) {
      use cells <- result.try(dict.get(totals, kind))
      use samples <- result.map(
        list.try_map(family.fields, fn(field) {
          use cell <- result.map(dict.get(cells, field.0))
          sample(
            family.name,
            "{kind=\"" <> kind <> "\"" <> field.1 <> "}",
            atomic.get(cell, 1),
          )
        }),
      )
      string.concat(samples)
    }),
  )
  string.concat([header(family.name, "counter", family.help), ..lines])
}

fn render_family(
  readings: Dict(a, Atomic),
  kind: String,
  family: metric.Family(a),
) -> Result(String, Nil) {
  use samples <- result.map(
    list.try_map(family.series, fn(series) {
      use cell <- result.map(dict.get(readings, series.0))
      sample(family.name, series.1, atomic.get(cell, 1))
    }),
  )
  string.concat([header(family.name, kind, family.help), ..samples])
}

fn stream_durations(
  registry: Registry,
  name: String,
  help: String,
  select: fn(Streams) -> Histogram,
) -> String {
  let samples =
    list.map([model.Responses, model.ChatCompletions], fn(p) {
      histogram.render(
        select(counters(registry, p)),
        name,
        "api_protocol=\"" <> model.protocol_name(p) <> "\"",
      )
    })
  string.concat([header(name, "histogram", help), ..samples])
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
