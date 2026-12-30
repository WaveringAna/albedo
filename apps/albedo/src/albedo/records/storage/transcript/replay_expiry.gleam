//// Drops the encrypted provider state of transcript rows past a retention.
//// Only the provider that sealed it can read that state. The row keeps its
//// summary and visible text, but shows a smaller size for its provider data.
////
//// Each session keeps the last row checked and the time of the oldest row
//// still waiting, so a sweep with nothing due reads no transcript rows.

import albedo/generated/sql/records/storage/transcript/replay_expiry_sql
import albedo_sdk/replay_expiry
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// How long a row keeps its encrypted provider state: seven days.
pub const retention_ms = 604_800_000

/// A timestamp this far ahead came from a wrong clock. Its row is passed over,
/// so it cannot hold back the rows after it.
const clock_skew_ms = 86_400_000

/// Rows and decoded payload bytes read at a time.
const page_rows = 64

const page_bytes = 2_097_152

/// Strips the rows older than the retention at `now_ms`, a page per
/// transaction while `more()` holds, and answers how many it rewrote. A
/// session `loaded` holds its history in memory, so it waits for a later
/// sweep. A row without a timestamp keeps its state.
pub fn expire(
  ledger: store.Store,
  now_ms: Int,
  loaded: fn(String) -> Bool,
  more: fn() -> Bool,
) -> Result(Int, String) {
  use due <- result.try(
    store.reading(ledger, replay_expiry_sql.due(
      db: _,
      cutoff: now_ms - retention_ms,
    )),
  )
  let sweep = Sweep(ledger, now_ms, loaded, more)
  list.try_fold(due, 0, fn(total, row) {
    expire_session(sweep, row.session, row.through, total)
  })
}

type Sweep {
  Sweep(
    ledger: store.Store,
    now_ms: Int,
    loaded: fn(String) -> Bool,
    more: fn() -> Bool,
  )
}

/// `total` plus the rows rewritten in `session` after the row `after`.
fn expire_session(
  sweep: Sweep,
  session: String,
  after: Int,
  total: Int,
) -> Result(Int, String) {
  use <- bool.guard(!sweep.more() || sweep.loaded(session), Ok(total))
  use rows <- result.try(
    store.reading(sweep.ledger, replay_expiry_sql.page(
      db: _,
      session:,
      after:,
      cutoff: sweep.now_ms - retention_ms,
      limit: page_rows,
      bytes: page_bytes,
    )),
  )
  let page = check(rows, after, sweep.now_ms)
  use #(rewritten, saved) <- result.try(save(sweep, session, page))
  let total = total + rewritten
  case saved && page.unfinished {
    True -> expire_session(sweep, session, page.through, total)
    False -> Ok(total)
  }
}

type Page {
  Page(
    /// The last row checked.
    through: Int,
    /// When the oldest row not yet checked was written.
    pending_from: Int,
    /// Whether older rows may follow this page.
    unfinished: Bool,
    stripped: List(Stripped),
  )
}

type Stripped {
  Stripped(seq: Int, read: BitArray, saved: transcript_codec.Stored)
}

/// Strips `rows` up to the first one still inside the retention.
fn check(
  rows: List(replay_expiry_sql.PageRow),
  after: Int,
  now_ms: Int,
) -> Page {
  let cutoff = now_ms - retention_ms
  let #(checked, waiting) =
    list.split_while(rows, fn(row) {
      case row.timestamp {
        Some(written) -> written <= cutoff || written > now_ms + clock_skew_ms
        None -> True
      }
    })
  let through =
    list.last(checked)
    |> result.map(fn(row) { row.seq })
    |> result.unwrap(after)
  let #(pending_from, unfinished) = case waiting, checked {
    [row, ..], _ -> #(option.unwrap(row.timestamp, now_ms), False)
    [], [] -> #(now_ms, False)
    [], _ -> #(cutoff, True)
  }
  let stripped =
    list.filter_map(checked, fn(row) {
      use read <- result.try(option.to_result(row.payload, Nil))
      use plain <- result.map(
        replay_expiry.strip(read) |> option.to_result(Nil),
      )
      Stripped(row.seq, read, transcript_codec.store(plain))
    })
  Page(through:, pending_from:, unfinished:, stripped:)
}

/// Writes the page, and answers how many rows it rewrote and whether its
/// progress was saved. A starting session registers itself on the writer, so
/// none can load between the check here and the commit. A row that changed
/// since it was read stays as it is, and a later sweep reads the page again.
fn save(
  sweep: Sweep,
  session: String,
  page: Page,
) -> Result(#(Int, Bool), String) {
  store.writing(sweep.ledger, fn(db) {
    use <- bool.guard(sweep.loaded(session), Ok(#(0, False)))
    store.transaction(db, fn() {
      use written <- result.try(
        list.try_map(page.stripped, write(db, session, _)),
      )
      let rewritten = list.length(list.flatten(written))
      use <- bool.guard(
        rewritten < list.length(page.stripped),
        Ok(#(rewritten, False)),
      )
      replay_expiry_sql.save_progress(
        db:,
        session:,
        through: page.through,
        pending_from: page.pending_from,
      )
      |> result.replace(#(rewritten, True))
    })
  })
}

fn write(
  db: sqlight.Connection,
  session: String,
  row: Stripped,
) -> Result(List(Int), String) {
  replay_expiry_sql.expire_row(
    db:,
    payload: row.saved.payload,
    raw_bytes: row.saved.raw_bytes,
    seq: row.seq,
    session:,
    expected: row.read,
  )
}
