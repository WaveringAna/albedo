//// Compresses the transcript rows saved before payloads were compressed, once
//// per home and before sessions start.

import albedo/generated/sql/kernel/migrations/cell_packing_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/generated/sql/records/storage/transcript/transcript_payloads_sql
import albedo/generated/sql/records/storage/transcript/transcript_text_sql
import albedo_clock
import albedo_sdk/migration
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// Rows and payload bytes per transaction.
const page_rows = 512

const page_bytes = 4_194_304

/// Repack inline rows, then share equal frames left by earlier forks.
/// Committed pages survive a restart: neither pass expands a row.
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
      use _ <- result.try(store.writing(ledger, prepare_copies))
      use shared <- result.try(migration.rewrite_pages(
        ledger,
        "transcript copies",
        copies,
      ))
      store.writing(ledger, fn(db) {
        store.transaction(db, fn() {
          use _ <- result.try(transcript_payloads_sql.finish_copies(db:))
          transcript_payloads_sql.mark_applied(
            db:,
            applied_at: albedo_clock.system_seconds(),
          )
        })
      })
      |> result.replace(rows + shared)
    }
  }
}

/// Replace old triggers even when every frame was already optimal.
fn prepare_copies(db: sqlight.Connection) -> Result(Nil, String) {
  use <- store.transaction(db)
  use <- without_rewrite_triggers(db)
  transcript_payloads_sql.index_copies(db:)
}

/// The last row of the page after `after`, and how many of its rows shrank.
fn page(
  db: sqlight.Connection,
  after: Int,
) -> Result(#(Option(Int), Int), String) {
  use rows <- result.try(transcript_payloads_sql.candidates(
    db:,
    after:,
    limit: page_rows,
    bytes: page_bytes,
  ))
  let smaller =
    list.filter_map(rows, fn(row) {
      use plain <- result.try(transcript_codec.stored_row(row.payload))
      let saved = transcript_codec.store(plain)
      case
        bit_array.byte_size(saved.payload) < bit_array.byte_size(row.payload)
      {
        True -> Ok(#(row.seq, saved))
        False -> Error(Nil)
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

fn copies(
  db: sqlight.Connection,
  after: Int,
) -> Result(#(Option(Int), Int), String) {
  use rows <- result.try(transcript_payloads_sql.copies(
    db:,
    after:,
    limit: page_rows,
    bytes: page_bytes,
  ))
  use acc, row <- list.try_fold(rows, #(None, 0))
  case row.original {
    None -> Ok(#(Some(row.seq), acc.1))
    Some(original) -> {
      use _ <- result.try(transcript_payloads_sql.save_copy(db:, original:))
      use linked <- result.map(transcript_payloads_sql.link_copies(
        db:,
        original:,
        copy: row.seq,
      ))
      #(Some(row.seq), acc.1 + list.length(linked))
    }
  }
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
