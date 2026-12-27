//// Only the monitor sees both the VM events and the decision not to log
//// them. A controlled burst checks that telemetry survives both log limits.

import albedo/observation/metrics_fixture
import albedo/observation/stalls
import albedo/telemetry/metric
import albedo_process/atomic
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{None}

// Gleam has no access to the VM's current monitor or its raw record sends.
@external(erlang, "erlang", "system_monitor")
fn current_monitor() -> Dynamic

@external(erlang, "erlang", "system_monitor")
fn restore(previous: Dynamic) -> Dynamic

type Kind {
  LongGc
  LongSchedule
  LargeHeap
  BusyPort
  BusyDistPort
}

type Event {
  Monitor(Pid, Kind, List(Nil))
}

@external(erlang, "erlang", "send")
fn send(pid: Pid, event: Event) -> Event

pub fn counts_stalls_even_when_their_lines_are_left_out_test() -> Nil {
  use registry <- metrics_fixture.record()
  let reports = process.new_subject()
  let readings = atomic.new(1)
  let previous = current_monitor()
  let monitor =
    stalls.start(
      stalls.Options(
        ..stalls.defaults(),
        name: None,
        long_gc: 3_600_000,
        long_schedule: 3_600_000,
        large_heap: 1_000_000_000,
        busy_port: False,
        tick_ms: 1,
        // One ordinary wake, then one jump. Freeze the clock so the whole
        // burst falls into the same window, even on a slow host.
        now: fn() {
          atomic.add(readings, 1, 1)
          case atomic.get(readings, 1) > 4 {
            True -> 5000
            False -> 0
          }
        },
        window_ms: 1,
        max_lines: 1,
        report: fn(_) {
          let resume = process.new_subject()
          process.send(reports, resume)
          assert process.receive(resume, 10_000) == Ok(Nil)
        },
      ),
    )
  albedo_protect.finally(
    fn() {
      // The wake spends the log budget. Hold the monitor in the reporter
      // until enough records are waiting to also cross the queue limit.
      let assert Ok(resume) = process.receive(reports, 10_000)
      assert metrics_fixture.value(registry, metric.StallWake) == 1
      assert metrics_fixture.samples(registry, metric.StallLateness) == 1
      let burst = [
        LongGc,
        LongSchedule,
        LongSchedule,
        LargeHeap,
        LargeHeap,
        LargeHeap,
        BusyPort,
        ..list.repeat(BusyDistPort, 110)
      ]
      list.each(burst, fn(kind) {
        let _ = send(monitor, Monitor(process.self(), kind, []))
        Nil
      })
      process.send(resume, Nil)
      // The window's summary is queued after all the records.
      let assert Ok(_) = process.receive(reports, 10_000)
      assert metrics_fixture.value(registry, metric.StallGc) == 1
      assert metrics_fixture.value(registry, metric.StallSchedule) == 2
      assert metrics_fixture.value(registry, metric.StallHeap) == 3
      assert metrics_fixture.value(registry, metric.StallPort) == 111
      let dropped = metrics_fixture.value(registry, metric.StallDropped)
      let suppressed = metrics_fixture.value(registry, metric.StallSuppressed)
      assert dropped > 0 && dropped < suppressed
      assert dropped + suppressed == list.length(burst)
    },
    fn() {
      process.kill(monitor)
      let _ = restore(previous)
      Nil
    },
  )
}
