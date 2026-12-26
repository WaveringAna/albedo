//// What a session's trace export reads: one captured boundary over its
//// transcript and provider requests, then bounded pages of each below it.
//// The rows are decoded without their image payloads, which no reader
//// here can fetch. These reads only observe committed rows, each page in
//// its own short read snapshot, so a long export holds no transaction.

import albedo_model as types
import albedo_process
import albedo_protect
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// How much of the history an export covers.
pub type Scope {
  /// Every row.
  WholeSession
  /// The rows from the newest user row on.
  LatestTurn
}

/// The rows and requests an export covers: transcript positions `first`
/// through `upper`, and the session's provider requests up to id
/// `request_upper`, captured in one read snapshot. `first` is `upper + 1`
/// when the scope holds no row.
pub type Bounds {
  Bounds(
    session: String,
    scope: Scope,
    first: Int,
    upper: Int,
    request_upper: Int,
  )
}

/// Captures the boundary of `scope` for `session`.
pub fn capture(
  ledger: storage.Storage,
  session: String,
  scope: Scope,
) -> Result(Bounds, String) {
  use _ <- result.try(permitted(ledger, "capture", session))
  storage.snapshot(ledger, fn(db) {
    let trace = storage.core(ledger).trace
    use #(upper, request_upper) <- result.try(trace.boundary(db, session))
    use first <- result.try(case scope {
      WholeSession -> Ok(1)
      LatestTurn ->
        trace.newest_user(db, session, upper)
        |> result.map(option.unwrap(_, upper + 1))
    })
    Ok(Bounds(session, scope, first, upper, request_upper))
  })
}

/// One transcript row below the boundary.
pub type Row {
  Row(
    position: Int,
    input: types.Input,
    timestamp: Option(Int),
    thought_ms: Option(Int),
    phase: Option(String),
    /// What a user-role row is, when the daemon recorded it.
    kind: Option(transcript.Kind),
    tool_title: Option(String),
    tool_failed: Bool,
    /// The turn the row belongs to, when recorded.
    turn_id: Option(String),
    /// The submission that wrote a user row, when recorded.
    input_id: Option(String),
    /// The provider request whose response this row records, when recorded
    /// and within the boundary.
    produced_by: Option(Int),
    /// The provider request that first sent this row, when recorded and
    /// within the boundary.
    first_sent_by: Option(Int),
    /// The files a person attached to a user row, as its submission recorded
    /// them: each name and decoded size, never a path or bytes.
    files: List(#(String, Int)),
  )
  /// A row whose stored payload does not decode.
  Undecodable(position: Int)
}

/// Calls `on_row` for every transcript row of `bounds`, then `on_request`
/// for every provider request, in order, all read inside one read snapshot,
/// so a request that attaches to a row or a row the history rewinds while
/// the export reads cannot change what it reads. Rows and requests past the
/// boundary are left out, and so is a link to one. Payloads are read in
/// pages of at most `budget` bytes.
///
/// The steps run on the calling process, one page at a time: the snapshot's
/// reader waits for each page to be taken before it reads the next, so the
/// caller may write files and check its own mailbox, and a step's error
/// stops the walk and frees the reader. A reader that waits five minutes for
/// a page to be taken gives up.
pub fn collect(
  ledger: storage.Storage,
  bounds: Bounds,
  budget: Int,
  acc: a,
  on_row: fn(a, Row) -> Result(a, e),
  on_request: fn(a, Request) -> Result(a, e),
) -> Result(Result(a, e), String) {
  use _ <- result.try(permitted(ledger, "collect", bounds.session))
  let pages = process.new_subject()
  let walker =
    process.spawn_unlinked(fn() {
      let walked =
        albedo_protect.rescue(fn() {
          storage.snapshot(ledger, fn(db) {
            albedo_protect.rescue(fn() {
              walk(storage.core(ledger).trace, db, bounds, budget, pages)
            })
            |> result.unwrap(Error("export read failed"))
          })
        })
        |> result.unwrap(Error("export read failed"))
      process.send(pages, Walked(walked))
    })
  let monitor = process.monitor(walker)
  let outcome = take(pages, monitor, acc, on_row, on_request)
  process.demonitor_process(monitor)
  albedo_process.unlink_and_kill(walker)
  outcome
}

type Item {
  RowItem(Row)
  RequestItem(Request)
}

type Page {
  Page(items: List(Item), taken: Subject(Bool))
  Walked(Result(Nil, String))
}

/// How long the reader waits for its page to be taken.
const take_ms = 300_000

fn take(
  pages: Subject(Page),
  monitor: process.Monitor,
  acc: a,
  on_row: fn(a, Row) -> Result(a, e),
  on_request: fn(a, Request) -> Result(a, e),
) -> Result(Result(a, e), String) {
  let next =
    process.new_selector()
    |> process.select(pages)
    |> process.select_specific_monitor(monitor, fn(_) {
      Walked(Error("export read stopped"))
    })
    |> process.selector_receive_forever
  case next {
    Walked(Ok(Nil)) -> Ok(Ok(acc))
    Walked(Error(reason)) -> Error(reason)
    Page(items, taken) -> {
      let stepped =
        list.try_fold(items, acc, fn(acc, item) {
          case item {
            RowItem(row) -> on_row(acc, row)
            RequestItem(request) -> on_request(acc, request)
          }
        })
      case stepped {
        Ok(acc) -> {
          process.send(taken, True)
          take(pages, monitor, acc, on_row, on_request)
        }
        Error(stop) -> {
          process.send(taken, False)
          Ok(Error(stop))
        }
      }
    }
  }
}

/// Reads every page on the snapshot's connection, handing each to the
/// caller and waiting until it is taken.
fn walk(
  trace: core_tables.Trace,
  db: sqlight.Connection,
  bounds: Bounds,
  budget: Int,
  pages: Subject(Page),
) -> Result(Nil, String) {
  let hand = fn(items: List(Item)) {
    let taken = process.new_subject()
    process.send(pages, Page(items, taken))
    case process.receive(taken, take_ms) {
      Ok(True) -> Ok(True)
      Ok(False) -> Ok(False)
      Error(Nil) -> Error("export reader was not taken")
    }
  }
  use going <- result.try(walk_rows(
    trace,
    db,
    bounds,
    budget,
    bounds.first - 1,
    hand,
  ))
  case going {
    False -> Ok(Nil)
    True -> walk_requests(trace, db, bounds, 0, hand)
  }
}

fn walk_rows(
  trace: core_tables.Trace,
  db: sqlight.Connection,
  bounds: Bounds,
  budget: Int,
  after: Int,
  hand: fn(List(Item)) -> Result(Bool, String),
) -> Result(Bool, String) {
  use page <- result.try(rows_after(trace, db, bounds, after, budget))
  case list.last(page) {
    Error(Nil) -> Ok(True)
    Ok(last) -> {
      use going <- result.try(hand(list.map(page, RowItem)))
      case going {
        False -> Ok(False)
        True -> walk_rows(trace, db, bounds, budget, last.position, hand)
      }
    }
  }
}

fn walk_requests(
  trace: core_tables.Trace,
  db: sqlight.Connection,
  bounds: Bounds,
  after: Int,
  hand: fn(List(Item)) -> Result(Bool, String),
) -> Result(Nil, String) {
  use page <- result.try(trace.requests(
    db,
    bounds.session,
    core_tables.RequestRange(
      first: bounds.first,
      upper: bounds.upper,
      after:,
      request_upper: bounds.request_upper,
      limit: 200,
    ),
  ))
  case list.last(page) {
    Error(Nil) -> Ok(Nil)
    Ok(last) -> {
      use going <- result.try(hand(list.map(page, RequestItem)))
      case going {
        False -> Ok(Nil)
        True -> walk_requests(trace, db, bounds, last.id, hand)
      }
    }
  }
}

fn rows_after(
  trace: core_tables.Trace,
  db: sqlight.Connection,
  bounds: Bounds,
  after: Int,
  budget: Int,
) -> Result(List(Row), String) {
  use sizes <- result.try(trace.sizes(db, bounds.session, after, bounds.upper))
  case within(sizes, budget, 0, None) {
    None -> Ok([])
    Some(last) ->
      trace.rows(db, bounds.session, after, last)
      |> result.map(list.map(_, row(_, bounds)))
  }
}

fn within_requests(id: Option(Int), bounds: Bounds) -> Option(Int) {
  case id {
    Some(id) if id <= bounds.request_upper -> Some(id)
    _ -> None
  }
}

/// The last position whose payload still fits `budget`; the first row
/// always does.
fn within(
  sizes: List(#(Int, Int)),
  budget: Int,
  used: Int,
  last: Option(Int),
) -> Option(Int) {
  case sizes {
    [] -> last
    [#(seq, bytes), ..rest] ->
      case last == None || used + bytes <= budget {
        True -> within(rest, budget, used + bytes, Some(seq))
        False -> last
      }
  }
}

fn row(row: core_tables.TraceRow, bounds: Bounds) -> Row {
  case transcript_codec.unpack(row.payload, no_image_payload) {
    Error(_) -> Undecodable(row.seq)
    Ok(input) ->
      Row(
        position: row.seq,
        input:,
        timestamp: row.timestamp,
        thought_ms: row.thought_ms,
        phase: row.phase,
        kind: option.then(row.kind, fn(text) {
          transcript.parse_kind(text) |> option.from_result
        }),
        tool_title: row.tool_title,
        tool_failed: row.tool_failed,
        turn_id: row.turn_id,
        input_id: row.input_id,
        produced_by: within_requests(row.produced_by, bounds),
        first_sent_by: within_requests(row.first_sent_by, bounds),
        files: row.files,
      )
  }
}

/// Exports never carry image bytes, so a stored image's payload is never
/// read: this reader refuses every one.
fn no_image_payload(_hash: String) -> Result(String, Nil) {
  Error(Nil)
}

/// One provider request the session sent, as an export reports it.
pub type Request =
  core_tables.TraceRequest

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo_sdk/trace_source", function, session)
}
