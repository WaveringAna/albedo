//// State transitions for progress reporting stay rate-limited without a server.

import albedo_clock
import albedo_ext_mcp/client/client_progress
import albedo_ext_mcp/protocol/progress.{Progress}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/option.{None, Some}

fn params(token: Int, value: Int) -> Dynamic {
  let assert Ok(value) =
    json.parse(
      json.object([
        #("progressToken", json.int(token)),
        #("progress", json.int(value)),
      ])
        |> json.to_string,
      decode.dynamic,
    )
  value
}

/// A stale flush must not report a value before the gap from an immediate report.
pub fn a_stale_flush_does_not_break_the_report_gap_test() -> Nil {
  let reports = process.new_subject()
  let timers = process.new_subject()
  let watches =
    client_progress.new()
    |> client_progress.watch(
      1,
      10_000,
      Some(client_progress.Reporting(10_000, "key", process.send(reports, _))),
      0,
      fn(delay) { albedo_clock.send_after(timers, delay, Nil) },
    )
  let assert #(watches, None) =
    client_progress.progressed(watches, params(1, 1), 0)
  let assert Ok(Progress(1.0, None, None)) = process.receive(reports, 0)
  let assert #(watches, Some(#(1, 900))) =
    client_progress.progressed(watches, params(1, 2), 100)
  let assert #(watches, None) =
    client_progress.progressed(watches, params(1, 3), 1005)
  let assert Ok(Progress(3.0, None, None)) = process.receive(reports, 0)
  let assert #(watches, Some(#(1, 995))) =
    client_progress.progressed(watches, params(1, 4), 1010)
  let watches = client_progress.flush(watches, 1, 1011)
  let assert Error(Nil) = process.receive(reports, 0)
  let watches = client_progress.flush(watches, 1, 2005)
  let assert Ok(Progress(4.0, None, None)) = process.receive(reports, 0)
  let _ = client_progress.forget(watches, 1)
  Nil
}
