//// Install the detach triggers before the first shared output. Committed
//// pages can be revisited after interruption: framed sources and linked
//// outcomes are never packed twice.

import albedo/generated/sql/kernel/migrations/cell_packing_sql as sql
import albedo/kernel/execution/cell_output
import albedo_bytes/packed
import albedo_sdk/migration
import albedo_sdk/store
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub const name = "cell_packing"

pub fn run(ledger: store.Store) -> Result(Int, String) {
  use _ <- result.try(store.query(ledger, sql.install_links))
  use applied <- result.try(store.reading(ledger, sql.applied))
  case applied {
    [] -> {
      use framed <- result.try(migration.rewrite_pages(
        ledger,
        "cell sources",
        sources,
      ))
      use shared <- result.try(migration.rewrite_pages(
        ledger,
        "cell outputs",
        outputs,
      ))
      store.query(ledger, sql.record_applied) |> result.replace(framed + shared)
    }
    _ -> Ok(0)
  }
}

fn sources(
  db: sqlight.Connection,
  after: Int,
) -> Result(#(Option(Int), Int), String) {
  use rows <- result.try(sql.sources(db:, after:))
  use acc, row <- list.try_fold(rows, #(None, 0))
  case packed.compress(<<row.source:utf8>>) {
    Some(frame) -> {
      use _ <- result.map(sql.store_source(
        db:,
        position: row.position,
        frame: Some(frame),
      ))
      #(Some(row.position), acc.1 + 1)
    }
    None -> Ok(#(Some(row.position), acc.1))
  }
}

fn outputs(
  db: sqlight.Connection,
  after: Int,
) -> Result(#(Option(Int), Int), String) {
  use rows <- result.try(sql.outputs(db:, after:))
  use acc, row <- list.try_fold(rows, #(None, 0))
  use changed <- result.map(case cell_output.stored_output(row.payload) {
    Ok(text) -> cell_output.share(db, row.session, row.seq, text)
    Error(_) -> Ok(0)
  })
  #(Some(row.seq), acc.1 + changed)
}
