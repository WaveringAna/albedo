//// Existing transcript reference and image BLOB migrations, in that order.

import albedo/generated/sql/records/storage/images_sql
import albedo/generated/sql/records/storage/migrations/image_store_sql
import albedo/records/storage/migrations/backup as snapshot
import albedo_sdk/image_codec
import albedo_sdk/images
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/list
import gleam/result
import sqlight

/// Moves inline images in existing transcript rows into `images`, once per
/// database. The database is first copied to `backup` with VACUUM INTO. Rows
/// are rewritten a page at a time, each page in its own transaction, so an
/// interrupted run resumes where it stopped (a rewritten row has nothing inline).
pub fn run(ledger: store.Store, backup: String) -> Result(Int, String) {
  use moved <- result.try(migrate_legacy(ledger, backup))
  use _ <- result.try(migrate_blobs(ledger, backup))
  Ok(moved)
}

fn migrate_legacy(ledger: store.Store, backup: String) -> Result(Int, String) {
  let read = images.reader(storage.host(ledger))
  use applied <- result.try(
    store.reading(ledger, fn(db) {
      image_store_sql.applied(db:)
      |> result.map(fn(rows) { rows != [] })
    }),
  )
  case applied {
    True -> Ok(0)
    False -> {
      use pending <- result.try(
        store.reading(ledger, image_store_sql.pending_transcript(db: _)),
      )
      use _ <- result.try(case pending {
        [0] -> Ok(Nil)
        _ -> {
          snapshot.image_store(ledger, backup)
        }
      })
      use moved <- result.try(migrate_pages(ledger, read, -1, 0))
      use _ <- result.try(
        store.writing(ledger, image_store_sql.mark_applied(db: _)),
      )
      Ok(moved)
    }
  }
}

/// Existing installations used TEXT for the base64 data. Convert in bounded
/// transactions after taking a copy of the database. SQLite's BLOB affinity
/// does not convert an existing TEXT value on its own.
fn migrate_blobs(ledger: store.Store, backup: String) -> Result(Nil, String) {
  use pending <- result.try(
    store.reading(ledger, image_store_sql.pending_blobs(db: _)),
  )
  case pending {
    [0] -> Ok(Nil)
    _ -> {
      use _ <- result.try(snapshot.image_store(ledger, backup))
      migrate_blob_pages(ledger)
    }
  }
}

fn migrate_blob_pages(ledger: store.Store) -> Result(Nil, String) {
  let page =
    store.query(ledger, fn(db) {
      use rows <- result.try(image_store_sql.legacy_blobs(
        db:,
        limit: migrate_page_rows,
      ))
      use _ <- result.try(
        store.transaction(db, fn() {
          list.try_each(rows, fn(row) {
            case image_codec.decode_legacy_base64(row.data) {
              Ok(bytes) ->
                image_store_sql.rewrite_image_data(
                  db:,
                  data: bytes,
                  hash: row.hash,
                )
              Error(_) -> Error("invalid base64 image at hash " <> row.hash)
            }
          })
        }),
      )
      Ok(list.length(rows))
    })
  case page {
    Ok(0) -> Ok(Nil)
    Ok(_) -> migrate_blob_pages(ledger)
    Error(e) -> Error("image blob migration failed: " <> e)
  }
}

/// Rows per migration transaction; a page of screenshot rows is tens of MB.
const migrate_page_rows = 16

fn migrate_pages(
  ledger: store.Store,
  read: fn(String) -> Result(String, Nil),
  after: Int,
  moved: Int,
) -> Result(Int, String) {
  let page =
    store.query(ledger, fn(db) {
      use rows <- result.try(image_store_sql.legacy_transcript(
        db:,
        after:,
        limit: migrate_page_rows,
      ))
      use count <- result.try(
        store.transaction(db, fn() {
          list.try_fold(rows, 0, fn(count, row) {
            migrate_page_row(ledger, db, read, count, row)
          })
        }),
      )
      Ok(#(count, list.last(rows) |> result.map(fn(row) { row.seq })))
    })
  case page {
    Error(e) -> Error("image store migration failed: " <> e)
    Ok(#(count, Ok(last))) -> migrate_pages(ledger, read, last, moved + count)
    Ok(#(count, Error(_))) -> Ok(moved + count)
  }
}

fn migrate_page_row(
  ledger: store.Store,
  db: sqlight.Connection,
  read: fn(String) -> Result(String, Nil),
  count: Int,
  row: image_store_sql.LegacyTranscriptRow,
) -> Result(Int, String) {
  case migrate_row(row.payload, read) {
    Keep -> Ok(count)
    Rewrite(payload, blobs) -> {
      use _ <- result.try(images.insert(storage.host(ledger), db, blobs))
      let saved = transcript_codec.store(payload)
      images_sql.write_transcript_payload(
        db:,
        payload: saved.payload,
        raw_bytes: saved.raw_bytes,
        seq: row.seq,
      )
      |> result.replace(count + 1)
    }
  }
}

type Migration {
  Keep
  Rewrite(payload: BitArray, blobs: List(#(String, String)))
}

/// One legacy row, rewritten when it held inline images that move to the image
/// table. A row that does not decode is kept for the loader to report.
fn migrate_row(
  payload: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Migration {
  case transcript_codec.unpack(payload, read) {
    Error(Nil) -> Keep
    Ok(input) ->
      case image_codec.externalize(input, read) {
        #(_, []) -> Keep
        #(stored, blobs) -> Rewrite(transcript_codec.pack(stored), blobs)
      }
  }
}
