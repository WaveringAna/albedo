//// Resumable classification of old payloads before session processes start.

import albedo/generated/sql/records/storage/migrations/transcript_classes_sql
import albedo/records/storage/transcript/transcript_rows
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/list
import gleam/option.{Some}
import gleam/result

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(store.query(
    ledger,
    transcript_classes_sql.index_transcript_classes,
  ))
  pages(ledger)
}

fn pages(ledger: store.Store) -> Result(Nil, String) {
  use count <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use rows <- result.try(transcript_classes_sql.unclassified(db:))
        use _ <- result.try(
          list.try_each(rows, fn(row) {
            case transcript_codec.classify(row.payload) {
              Ok(class) ->
                transcript_classes_sql.set_class(
                  db:,
                  row_class: Some(class),
                  seq: row.seq,
                )
              // Healing writes the note's class with it.
              Error(Nil) ->
                transcript_rows.heal_in(db, row.session, row.seq, row.payload)
                |> result.replace(Nil)
            }
          }),
        )
        Ok(list.length(rows))
      })
    }),
  )
  case count {
    0 -> Ok(Nil)
    _ -> pages(ledger)
  }
}
