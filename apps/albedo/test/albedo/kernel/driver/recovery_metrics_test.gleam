//// The driver alone sees repeated transport losses across hello replay and
//// retains a cell's monotonic start after the first reply. Step it against a
//// ledger with controlled failures; neither a retry nor a replay is a sample.

import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/link
import albedo/kernel/process/native
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import gleam/bit_array
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}

fn idle() -> driver.State {
  driver.State(
    ..driver.detached(
      process.self(),
      kernel_link_fixture.new(),
      fn(_, _) { "{\"ok\":true,\"value\":null}" },
      "test",
    ),
    clock: driver.Clock(
      ..driver.real_clock(),
      now: fn() { 1000 },
      after: fn(_, tick) {
        let timer = process.send_after(process.new_subject(), 10_000, tick)
        let _cancelled = process.cancel_timer(timer)
        timer
      },
    ),
  )
}

fn step(state: driver.State, message: driver.Message) -> driver.State {
  let assert driver.Continue(next) = driver_owner.step(state, message)
  next
}

fn receive_packet(state: driver.State, packet: json.Json) -> driver.State {
  let data = packet |> json.to_string |> bit_array.from_string
  step(state, driver.FromKernel(native.Data(data)))
}

fn hello(state: driver.State, protocol: Int) -> driver.State {
  let opened =
    driver.State(
      ..state,
      conn: Some(driver.Relay(process.self())),
      reattach: None,
      greeted: False,
    )
  receive_packet(
    opened,
    json.object([#("hello", json.object([#("protocol", json.int(protocol))]))]),
  )
}

pub fn only_compatible_hello_with_replay_finishes_an_outage_test() -> Nil {
  use registry <- metrics_fixture.record()
  let lost = driver.FromKernel(native.Exited(1))
  let first = idle() |> hello(driver.protocol) |> step(lost)
  let broken =
    link.Link(..first.link, pending: fn() { Error("ledger unavailable") })
  let retry = hello(driver.State(..first, link: broken), driver.protocol)
  assert metrics_fixture.value(registry, metric.ReconnectStarted) == 1
  assert metrics_fixture.samples(registry, metric.KernelReconnect) == 0

  let recovered =
    hello(driver.State(..retry, link: first.link), driver.protocol)
  let stale = recovered |> step(lost) |> hello(driver.protocol + 1)
  let abandoned = step(stale, lost)
  let assert driver.Halt =
    driver_owner.step(
      abandoned,
      driver.FromCaller(driver.Detach(process.new_subject())),
    )
  assert metrics_fixture.value(registry, metric.ReconnectStarted) == 3
  assert metrics_fixture.value(registry, metric.ReconnectRecovered) == 1
  assert metrics_fixture.value(registry, metric.ReconnectAbandoned) == 2
  assert metrics_fixture.samples(registry, metric.KernelReconnect) == 1
}

fn frame(state: driver.State, body: json.Json) -> driver.State {
  receive_packet(
    state,
    json.object([
      #("seq", json.int(state.in_seq + 1)),
      #("ack", json.int(state.out)),
      #("frame", body),
    ]),
  )
}

fn done(id: String, status: String) -> json.Json {
  json.object([
    #("type", json.string("done")),
    #("id", json.string(id)),
    #("status", json.string(status)),
    #("output", json.string("")),
    #("value", json.string("")),
    #("truncated", json.bool(False)),
  ])
}

fn at(state: driver.State, ms: Int) -> driver.State {
  driver.State(..state, clock: driver.Clock(..state.clock, now: fn() { ms }))
}

fn finish(state: driver.State, outcome: json.Json) -> driver.State {
  let call =
    json.object([
      #("type", json.string("call")),
      #("id", json.string("call")),
      #("method", json.string("cells.finish")),
      #("args", json.object([#("id", json.string("a")), #("outcome", outcome)])),
    ])
  let pending = frame(state, call)
  let assert Ok(reply) = process.receive(driver.ticks(process.self()), 2000)
  step(pending, driver.FromTimer(reply))
}

fn start(durable: Bool) -> driver.State {
  let data =
    json.object([
      #("type", json.string("execute")),
      #("id", json.string("a")),
      #("code", json.string("pass")),
      #("durable", json.bool(durable)),
    ])
    |> json.to_string
  let execute =
    driver.FromCaller(driver.Execute(
      process.new_subject(),
      "a",
      data,
      300_000,
      None,
    ))
  idle() |> hello(driver.protocol) |> step(execute)
}

pub fn terminal_latency_survives_the_background_reply_but_not_replay_test() -> Nil {
  use registry <- metrics_fixture.record()
  let background = fn(durable) {
    start(durable) |> at(61_000) |> frame(done("a", "backgrounded"))
  }
  let durable = background(True) |> at(82_250)
  let transient = background(False) |> at(74_000)
  let ended = done("a", "ok")
  // Even an accepting host cannot establish a start for a different id.
  let _wrong = finish(durable, done("other", "ok"))
  let _nonterminal = finish(durable, done("a", "backgrounded"))
  let _not_durable = finish(transient, ended)
  let rejected = driver.State(..durable, host: fn(_, _) { "{\"ok\":false}" })
  let _failed = finish(rejected, ended)
  assert metrics_fixture.samples(registry, metric.CellTerminal) == 0

  let _replayed = durable |> finish(ended) |> finish(ended) |> frame(ended)
  assert metrics_fixture.value(
      registry,
      metric.CellTerminalFinish(metric.TerminalSuccess),
    )
    == 1
  assert metrics_fixture.seconds(registry, metric.CellTerminal) == 81.25

  // A successful host reply does not turn a failed cell into a success.
  let failed = done("a", "error")
  let _saved = background(True) |> at(65_000) |> finish(failed)
  assert metrics_fixture.value(
      registry,
      metric.CellTerminalFinish(metric.TerminalError),
    )
    == 1
  let _late = transient |> frame(failed) |> frame(failed)
  let interrupted = done("a", "interrupted")
  let _direct =
    start(True) |> at(3500) |> frame(interrupted) |> frame(interrupted)
  assert metrics_fixture.value(
      registry,
      metric.CellTerminalLate(metric.TerminalError),
    )
    == 1
  assert metrics_fixture.value(
      registry,
      metric.CellTerminalDirect(metric.TerminalInterrupted),
    )
    == 1
  assert metrics_fixture.samples(registry, metric.CellTerminal) == 4
  assert metrics_fixture.seconds(registry, metric.CellTerminal) == 220.75
}
