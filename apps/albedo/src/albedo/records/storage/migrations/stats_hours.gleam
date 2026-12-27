//// Hourly counts of what was done here, so `GET /stats` reads a few rows
//// instead of the transcript: typed messages, stops, thinking time, turns
//// and how they ended, Python cells, tool calls by name, and sessions by
//// workspace. Like `usage_hours`, deleting a session leaves its counts.
////
//// The migration only installs the triggers and marks the rows that exist as
//// waiting; `drain` counts those in the background, a bounded chunk per
//// store turn, so startup never waits for a long history. See
//// robot-docs/stats.md.

import albedo/generated/sql/records/storage/migrations/stats_hours_sql
import albedo_clock
import albedo_env/log
import albedo_process
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// How far the backfill has got, in source rows.
pub type Gathering {
  Gathering(done: Int, total: Int)
}

/// One chunk the backfill counted: its source table and how long it held the
/// store.
pub type Chunk {
  Chunk(source: String, held_ms: Int)
}

/// Installs the triggers that keep `stats_hours`, once. A home without them
/// marks every existing row as waiting for the backfill in the same
/// transaction, through a watermark per source table, and each trigger skips
/// a row the backfill has still to reach. A home whose older build installed
/// unguarded triggers after a blocking backfill is already whole: its
/// triggers are replaced and nothing waits.
///
/// A row counts where its session was worked in here: not while a transfer
/// imports the session, and not a row a fork or rewind copied from before the
/// session was created. Typed messages and stops count only in sessions
/// without a parent.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use state <- result.try(
        stats_hours_sql.trigger_state(db:)
        |> albedo_sqlite.first(missing: "schema unreadable"),
      )
      case state {
        0 -> {
          use _ <- result.try(stats_hours_sql.mark_pending(db:))
          stats_hours_sql.maintain_stats_hours(db:)
        }
        1 -> stats_hours_sql.maintain_stats_hours(db:)
        _ -> Ok(Nil)
      }
    })
  })
}

/// How far the backfill has got, or `None` once every row is counted.
pub fn progress(db: sqlight.Connection) -> Result(Option(Gathering), String) {
  use row <- result.map(
    stats_hours_sql.progress(db:)
    |> albedo_sqlite.first(missing: "stats backfill unreadable"),
  )
  case row.pending {
    0 -> None
    _ -> Some(Gathering(int.min(row.done, row.total), row.total))
  }
}

/// Counts up to `rows(table)` waiting rows of the next source table in one
/// transaction, recording how far it got in the same one, so a crash keeps or
/// loses the chunk whole. Returns `None` when nothing waits.
pub fn gather(
  ledger: store.Store,
  rows: fn(String) -> Int,
) -> Result(Option(Chunk), String) {
  store.writing(ledger, fn(db) {
    store.transaction(db, fn() {
      use next <- result.try(stats_hours_sql.next_source(db:))
      case next {
        [] -> Ok(None)
        [source, ..] -> {
          let started = albedo_clock.monotonic_ms()
          use _ <- result.map(gather_from(db, source, rows(source.source)))
          Some(Chunk(source.source, albedo_clock.monotonic_ms() - started))
        }
      }
    })
  })
}

fn gather_from(
  db: sqlight.Connection,
  source: stats_hours_sql.SourceRow,
  limit: Int,
) -> Result(Nil, String) {
  let after = source.counted_through
  let watermark = source.watermark
  use #(span, backfill) <- result.try(case source.source {
    "input_turns" ->
      Ok(#(stats_hours_sql.span_turns, stats_hours_sql.backfill_turns))
    "sessions" ->
      Ok(#(stats_hours_sql.span_sessions, stats_hours_sql.backfill_sessions))
    "cells" -> Ok(#(stats_hours_sql.span_cells, stats_hours_sql.backfill_cells))
    "transcript_calls" ->
      Ok(#(stats_hours_sql.span_calls, stats_hours_sql.backfill_calls))
    "transcript" ->
      Ok(#(stats_hours_sql.span_transcript, stats_hours_sql.backfill_transcript))
    other -> Error("unknown stats backfill source " <> other)
  })
  use chunk <- result.try(
    span(db, after, watermark, limit)
    |> albedo_sqlite.first(missing: "stats backfill span unreadable"),
  )
  // A short chunk reached the watermark, whatever rows were deleted before it.
  let through = case chunk.through {
    Some(through) if chunk.rows >= limit -> through
    _ -> watermark
  }
  use _ <- result.try(backfill(db, after, through))
  stats_hours_sql.advance(
    db:,
    source: source.source,
    through:,
    rows: chunk.rows,
  )
}

/// The store time one chunk aims for, so a request waits at most about this
/// long behind it.
const chunk_target_ms = 25

const first_chunk_rows = 200

const fewest_chunk_rows = 50

const most_chunk_rows = 20_000

/// The pause between chunks, which leaves the writer to requests.
const chunk_pause_ms = 5

/// Counts every waiting row a chunk at a time, at low priority, sizing each
/// table's next chunk from its last one's store time. Stops when nothing
/// waits, the store closes or a chunk fails, which the next start retries.
pub fn drain(ledger: store.Store) -> Nil {
  albedo_process.lower_priority()
  drain_from(ledger, Drained(dict.new(), 0, 0, albedo_clock.monotonic_ms()))
}

type Drained {
  Drained(sizes: Dict(String, Int), chunks: Int, longest_ms: Int, started: Int)
}

fn drain_from(ledger: store.Store, drained: Drained) -> Nil {
  let size = fn(source) {
    dict.get(drained.sizes, source) |> result.unwrap(first_chunk_rows)
  }
  case gather(ledger, size) {
    Ok(Some(Chunk(source, held))) -> {
      albedo_clock.sleep(chunk_pause_ms)
      let rows = size(source)
      let next =
        rows * chunk_target_ms / int.max(held, 1)
        |> int.min(rows * 3 / 2)
        |> int.clamp(fewest_chunk_rows, most_chunk_rows)
      drain_from(
        ledger,
        Drained(
          ..drained,
          sizes: dict.insert(drained.sizes, source, next),
          chunks: drained.chunks + 1,
          longest_ms: int.max(drained.longest_ms, held),
        ),
      )
    }
    Ok(None) ->
      case drained.chunks {
        0 -> Nil
        chunks ->
          log.debug(
            "stats: counted older history in "
            <> int.to_string(chunks)
            <> " chunks, "
            <> int.to_string(albedo_clock.monotonic_ms() - drained.started)
            <> " ms, longest "
            <> int.to_string(drained.longest_ms)
            <> " ms",
          )
      }
    Error(reason) -> log.warning("stats backfill stopped: " <> reason)
  }
}
