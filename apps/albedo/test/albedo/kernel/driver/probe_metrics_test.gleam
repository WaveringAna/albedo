//// Probe metrics must count pings, not timer firings, and never time an
//// abandoned ping. Only the driver sees dispatch, pongs and transport loss
//// together; step it with this process as its relay.

import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/observation/metrics_fixture
import albedo/telemetry/metric
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/option.{Some}

fn step(state: driver.State, message: driver.Message) -> driver.State {
  let assert driver.Continue(next) = driver_owner.step(state, message)
  next
}

fn ping() -> Int {
  let relay = launch.commands(process.self(), process.self())
  let assert Ok(launch.Command(data)) = process.receive(relay, 10_000)
  let assert Ok(seq) =
    json.parse_bits(
      bytes_tree.to_bit_array(data),
      decode.at(["ping"], decode.int),
    )
  seq
}

fn pong(seq: Int) -> driver.Message {
  let frame = "{\"pong\":" <> int.to_string(seq) <> "}"
  driver.FromKernel(native.Data(bit_array.from_string(frame)))
}

pub fn two_misses_then_a_pong_and_a_lost_ping_yield_one_sample_test() -> Nil {
  use registry <- metrics_fixture.record()
  let idle =
    driver.State(
      ..driver.detached(
        process.self(),
        kernel_link_fixture.new(),
        fn(_, _) { "" },
        "test",
      ),
      conn: Some(driver.Relay(process.self())),
      greeted: True,
      // The test delivers ticks itself. Do not leave a reattach timer running.
      clock: driver.Clock(..driver.real_clock(), after: fn(_, tick) {
        let timer = process.send_after(process.new_subject(), 10_000, tick)
        let _cancelled = process.cancel_timer(timer)
        timer
      }),
    )
  let tick = driver.FromTimer(driver.ProbeTick)
  let idle = step(idle, tick)
  let busy = step(driver.State(..idle, cells: 1), tick)
  let first = ping()
  let waiting = busy |> step(tick) |> step(pong(first + 1)) |> step(tick)
  assert metrics_fixture.value(registry, metric.ProbeTick) == 2
  assert metrics_fixture.samples(registry, metric.ProbeRoundtrip) == 0

  let waiting = waiting |> step(pong(first)) |> step(tick)
  assert ping() != first
  let lost =
    waiting |> step(pong(first)) |> step(driver.FromKernel(native.Exited(1)))
  // Loss abandons the second dispatch immediately. A tick that resets
  // liveness while the connection is down cannot count it again.
  assert metrics_fixture.value(registry, metric.ProbeAbandoned) == 1
  let _reset = step(lost, tick)
  assert metrics_fixture.value(registry, metric.ProbeStarted) == 2
  assert metrics_fixture.value(registry, metric.ProbeTick) == 2
  assert metrics_fixture.value(registry, metric.ProbeAnswered) == 1
  assert metrics_fixture.value(registry, metric.ProbeAbandoned) == 1
  assert metrics_fixture.value(registry, metric.ProbeDisconnected) == 1
  assert metrics_fixture.samples(registry, metric.ProbeRoundtrip) == 1
}
