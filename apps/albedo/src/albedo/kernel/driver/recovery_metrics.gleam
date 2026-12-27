//// Recovery and terminal observations for the kernel driver. The driver owns
//// the reconnect timer and both sets of live cells; lookups run synchronously.

import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/frame as kernel_frame
import albedo/telemetry/metric
import albedo/telemetry/metrics
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{type Option, None, Some}

/// Repeated transport failures during one outage share the first start.
@internal
pub fn start_reconnect(started_us: Option(Int)) -> Option(Int) {
  case started_us {
    Some(_) -> started_us
    None -> {
      metrics.count(metric.ReconnectStarted)
      metrics.timer()
    }
  }
}

/// Only a compatible hello with successful replay recovers the connection.
@internal
pub fn finish_reconnect(
  started_us: Option(Int),
  recovered recovered: Bool,
) -> Nil {
  case started_us, recovered {
    None, _ -> Nil
    Some(_), False -> metrics.count(metric.ReconnectAbandoned)
    Some(_), True -> {
      metrics.elapsed(metric.KernelReconnect, started_us)
      metrics.count(metric.ReconnectRecovered)
    }
  }
}

fn terminal(
  frame: kernel_frame.Frame,
) -> Option(#(String, metric.TerminalResult)) {
  case frame.kind, frame.id {
    kernel_frame.Done(Some(status)), Some(id) ->
      case status {
        cell_status.Succeeded -> Some(#(id, metric.TerminalSuccess))
        cell_status.Failed -> Some(#(id, metric.TerminalError))
        cell_status.Interrupted -> Some(#(id, metric.TerminalInterrupted))
        cell_status.Backgrounded -> None
      }
    _, _ -> None
  }
}

/// Use the original dispatch clock on both sides of a background reply. A
/// claim, replay or synthetic interruption without a live start has no sample.
@internal
pub fn observe_done(
  frame: kernel_frame.Frame,
  now: fn() -> Int,
  lookup: fn(String, metric.TerminalResult) -> Option(#(metric.Counter, Int)),
) -> Nil {
  case terminal(frame) {
    None -> Nil
    Some(#(id, outcome)) -> {
      use <- bool.guard(when: !metrics.enabled(), return: Nil)
      case lookup(id, outcome) {
        Some(#(counter, at)) -> record_terminal(counter, now() - at)
        None -> Nil
      }
    }
  }
}

fn record_terminal(source: metric.Counter, milliseconds: Int) -> Nil {
  metrics.observe_us(metric.CellTerminal, milliseconds * 1000)
  metrics.count(source)
}

/// A durable background cell sends its terminal frame inside cells.finish.
/// Time receipt before the host worker runs, not when it returns.
@internal
pub fn finish_elapsed(
  id: String,
  frame: Dynamic,
  now: fn() -> Int,
  durable_start: fn() -> Option(Int),
) -> Option(#(metric.TerminalResult, Int)) {
  use <- bool.guard(when: !metrics.enabled(), return: None)
  let outcome =
    decode.run(frame, decode.at(["args", "outcome"], decode.dynamic))
  case durable_start(), outcome {
    Some(at), Ok(done) ->
      case terminal(kernel_frame.read(done)) {
        Some(#(reported, result)) if reported == id ->
          Some(#(result, now() - at))
        _ -> None
      }
    _, _ -> None
  }
}

/// Publish only if the fresh call passed host validation.
@internal
pub fn observe_finish(
  elapsed: Option(#(metric.TerminalResult, Int)),
  answer: String,
) -> Nil {
  case elapsed {
    None -> Nil
    Some(#(result, ms)) ->
      case json.parse(answer, decode.at(["ok"], decode.bool)) {
        Ok(True) -> record_terminal(metric.CellTerminalFinish(result), ms)
        _ -> Nil
      }
  }
}
