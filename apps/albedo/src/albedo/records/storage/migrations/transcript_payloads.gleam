//// Compresses the transcript rows saved before payloads were compressed, once
//// per home and before sessions start.

import albedo/generated/sql/kernel/migrations/cell_packing_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/generated/sql/records/storage/migrations/transcript_payloads_sql
import albedo/generated/sql/records/storage/transcript/transcript_text_sql
import albedo_clock
import albedo_sdk/migration
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Rows and payload bytes per transaction.
const page_rows = 512

const page_bytes = 4_194_304

/// Compresses each row that gets smaller, a page per transaction, and returns
/// how many it rewrote. An interrupted run starts over and skips the rows
/// already compressed.
pub fn run(ledger: store.Store) -> Result(Int, String) {
  use applied <- result.try(
    store.reading(ledger, transcript_payloads_sql.applied(db: _)),
  )
  case applied {
    [_, ..] -> Ok(0)
    [] -> {
      use rows <- result.try(migration.rewrite_pages(
        ledger,
        "transcript payloads",
        page,
      ))
      store.writing(ledger, transcript_payloads_sql.mark_applied(
        db: _,
        applied_at: albedo_clock.system_seconds(),
      ))
      |> result.replace(rows)
    }
  }
}

/// The last row of the page after `after`, and how many of its rows shrank.
fn page(
  db: sqlight.Connection,
  after: Int,
) -> Result(#(Option(Int), Int), String) {
  use rows <- result.try(transcript_payloads_sql.uncompressed(
    db:,
    after:,
    limit: page_rows,
    bytes: page_bytes,
  ))
  let smaller =
    list.filter_map(rows, fn(row) {
      let saved = transcript_codec.store(row.payload)
      case saved.raw_bytes {
        Some(_) -> Ok(#(row.seq, saved))
        None -> Error(Nil)
      }
    })
  use _ <- result.map(case smaller {
    [] -> Ok(Nil)
    _ ->
      without_rewrite_triggers(db, fn() { list.try_each(smaller, write(db, _)) })
  })
  let last =
    list.last(rows) |> result.map(fn(row) { row.seq }) |> option.from_result
  #(last, list.length(smaller))
}

fn write(
  db: sqlight.Connection,
  row: #(Int, transcript_codec.Stored),
) -> Result(Nil, String) {
  let #(seq, saved) = row
  transcript_payloads_sql.compress_row(
    db:,
    payload: saved.payload,
    raw_bytes: saved.raw_bytes,
    seq:,
  )
}

/// A compressed row still says the same thing, so the triggers that drop its
/// search entry and record a rewrite must not see it. The caller's
/// transaction puts them back if `run` fails.
fn without_rewrite_triggers(
  db: sqlight.Connection,
  run: fn() -> Result(Nil, String),
) -> Result(Nil, String) {
  use linked <- result.try(transcript_payloads_sql.output_trigger(db:))
  use _ <- result.try(transcript_payloads_sql.pause_rewrite_triggers(db:))
  use _ <- result.try(run())
  use _ <- result.try(conversation_sql.track_rewritten_rows(db:))
  use _ <- result.try(transcript_text_sql.reindex_rewritten_rows(db:))
  // A home upgraded straight from inline cells has no links yet.
  case linked {
    [] -> Ok(Nil)
    _ -> cell_packing_sql.install_links(db:)
  }
}
