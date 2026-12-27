//// The requests an MCP client asked a server to report progress on
//// (2026-07-28 basic/patterns/progress), kept apart from `client`, which owns
//// their timers. Each notification that moves a request forward counts as
//// hearing from the server, which keeps its wait going up to its ceiling, and
//// reaches its `report` at most once every `report_gap_ms`.

import albedo_clock
import albedo_ext_mcp/protocol/jsonrpc.{type Incoming}
import albedo_ext_mcp/protocol/progress
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What a request asking for progress carries: the longest it may wait in
/// all (ms), the key its caller may cancel it by, and where the progress the
/// client accepts goes, at most every `report_gap_ms` and the latest first.
/// `report` runs in the client's process, so it must not block: send what it
/// is given to a process of the caller's.
pub type Reporting {
  Reporting(ceiling: Int, key: String, report: fn(progress.Progress) -> Nil)
}

/// The least time between two reports of one request's progress, in ms
/// (2026-07-28 basic/patterns/progress: "Both parties SHOULD implement rate
/// limiting to prevent flooding").
pub const report_gap_ms = 1000

/// One request. Each notification that moves it forward counts as hearing
/// from the server, so its `idle` wait (ms) runs from `heard`, the latest such
/// time, while `ceiling_timer` ends it at `ceiling` however much progress
/// comes. `last` is the progress accepted last. Updates go to `report` at most
/// every `report_gap_ms` after `reported`, the last report (None before the
/// first); `held` is the newest one waiting for that gap to end. `ceiling`,
/// `heard` and `reported` are monotonic milliseconds.
type Watched {
  Watched(
    idle: Int,
    ceiling: Int,
    ceiling_timer: process.Timer,
    heard: Int,
    last: Option(Float),
    reported: Option(Int),
    held: Option(progress.Progress),
    key: String,
    report: fn(progress.Progress) -> Nil,
  )
}

/// A client's pending requests that asked for progress, by id.
pub opaque type Watches {
  Watches(watched: Dict(Int, Watched))
}

pub fn new() -> Watches {
  Watches(dict.new())
}

/// `watches` with request `id`, sent at `now` with a `timeout` wait, added
/// when it asks for progress, its ceiling's timer started by `start`, which
/// takes the delay in ms.
pub fn watch(
  watches: Watches,
  id: Int,
  timeout: Int,
  reporting: Option(Reporting),
  now: Int,
  start: fn(Int) -> process.Timer,
) -> Watches {
  case reporting {
    None -> watches
    Some(Reporting(ceiling, key, report)) -> {
      let watched =
        Watched(
          idle: timeout,
          ceiling: now + albedo_clock.delay_ms(ceiling),
          ceiling_timer: start(ceiling),
          heard: now,
          last: None,
          reported: None,
          held: None,
          key:,
          report:,
        )
      Watches(dict.insert(watches.watched, id, watched))
    }
  }
}

/// The watched request its caller asked for with `key`; none for "".
pub fn keyed(watches: Watches, key: String) -> Result(Int, Nil) {
  use <- bool.guard(key == "", Error(Nil))
  dict.to_list(watches.watched)
  |> list.find(fn(entry) { { entry.1 }.key == key })
  |> result.map(fn(entry) { entry.0 })
}

/// `watches` without request `id`, its ceiling's timer stopped.
pub fn forget(watches: Watches, id: Int) -> Watches {
  case dict.get(watches.watched, id) {
    Ok(watched) -> {
      process.cancel_timer(watched.ceiling_timer)
      Watches(dict.delete(watches.watched, id))
    }
    Error(Nil) -> watches
  }
}

/// How long request `id` may still wait at `now`, when progress was heard
/// since its wait began and its ceiling has not passed: the timer that just
/// fired is then early.
pub fn still_heard(watches: Watches, id: Int, now: Int) -> Option(Int) {
  case dict.get(watches.watched, id) {
    Ok(watched) if now < watched.ceiling -> {
      let remaining = watched.heard + albedo_clock.delay_ms(watched.idle) - now
      case remaining > 0 {
        True -> Some(remaining)
        False -> None
      }
    }
    _ -> None
  }
}

/// Whether a message an HTTP worker heard on the response stream of `request`
/// may be handled. Progress counts only on the stream of the request its token
/// names, never on the server's own stream: a 2026-07-28 server's progress
/// "MUST relate to the originating client request" and is not delivered on the
/// listen stream (basic/transports/streamable-http), and a 2025-11-25 server's
/// SHOULD. A resumed stream is still its request's.
pub fn related(message: Incoming, request: Option(Int)) -> Bool {
  case message {
    jsonrpc.Notification("notifications/progress", params) ->
      case progress.notification(params) {
        Ok(#(token, _)) -> Some(token) == request
        Error(Nil) -> False
      }
    _ -> True
  }
}

/// Accepts a progress notification heard at `now` for the request it names,
/// when it moves that request forward: it counts as hearing from the server,
/// and is reported unless the last report went out less than `report_gap_ms`
/// ago; then it is held, replacing any update held before it, and the first
/// held asks for a `flush` of that request in the remaining monotonic ms. One
/// for a request that did not ask for progress, or that does not advance,
/// changes nothing. Neither starts a wait over: an expired wait checks
/// `still_heard`.
pub fn progressed(
  watches: Watches,
  params: Dynamic,
  now: Int,
) -> #(Watches, Option(#(Int, Int))) {
  let found = {
    use #(id, update) <- result.try(progress.notification(params))
    use watched <- result.try(dict.get(watches.watched, id))
    use <- bool.guard(!progress.advances(watched.last, update), Error(Nil))
    Ok(#(id, watched, update))
  }
  case found {
    Ok(#(id, watched, update)) -> {
      let watched = Watched(..watched, heard: now, last: Some(update.progress))
      let #(watched, flush) = accept(watched, update, now)
      let flush = option.map(flush, fn(after) { #(id, after) })
      #(Watches(dict.insert(watches.watched, id, watched)), flush)
    }
    Error(Nil) -> #(watches, None)
  }
}

/// Reports `update` now, or holds it while the gap since the last report
/// runs, answering how long until it ends when nothing was held before.
fn accept(
  watched: Watched,
  update: progress.Progress,
  now: Int,
) -> #(Watched, Option(Int)) {
  let gap = albedo_clock.delay_ms(report_gap_ms)
  case watched.reported, watched.held {
    Some(reported), None if now - reported < gap -> #(
      Watched(..watched, held: Some(update)),
      Some(reported + gap - now),
    )
    Some(reported), Some(_) if now - reported < gap -> #(
      Watched(..watched, held: Some(update)),
      None,
    )
    _, _ -> {
      watched.report(update)
      #(Watched(..watched, reported: Some(now), held: None), None)
    }
  }
}

/// Reports the update request `id` holds at `now`, if it still runs.
pub fn flush(watches: Watches, id: Int, now: Int) -> Watches {
  let gap = albedo_clock.delay_ms(report_gap_ms)
  case dict.get(watches.watched, id) {
    Ok(Watched(reported: Some(reported), ..)) if now - reported < gap -> watches
    Ok(Watched(held: Some(update), ..) as watched) -> {
      watched.report(update)
      let watched = Watched(..watched, reported: Some(now), held: None)
      Watches(dict.insert(watches.watched, id, watched))
    }
    _ -> watches
  }
}
