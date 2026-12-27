//// Deleting a row makes SQLite look up each foreign key's child rows. A
//// child column no index leads turns that into a scan per deleted row: a
//// 2,253-row session once took 45 s on the writer. Every table core and the
//// default extensions create is read here, from the schema a daemon builds
//// at startup, so a new table or key without its index fails at once.

import albedo/runtime
import albedo/session/registry
import albedo_sdk/store
import albedo_sqlite
import gleam/dict
import gleam/dynamic/decode
import gleam/list
import gleam/set
import gleam/string
import sqlight

pub fn every_foreign_key_leads_an_index_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(missing) = store.query(ledger, unindexed_keys)
  let assert Ok(tables) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT count(*) FROM sqlite_master WHERE type='table'",
        on: db,
        with: [],
        expecting: decode.field(0, decode.int, decode.success),
      )
    })
  // The default extensions' tables are part of the schema read.
  let assert [count] = tables
  assert count > 50
  assert missing == []
  runtime.stop(host)
}

/// `table.column+column` for each foreign key whose columns no index starts
/// with. An INTEGER PRIMARY KEY is the rowid, which needs none.
fn unindexed_keys(db: sqlight.Connection) -> Result(List(String), String) {
  let names = decode.field(0, decode.string, decode.success)
  use tables <- try(albedo_sqlite.rows(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    on: db,
    with: [],
    expecting: names,
  ))
  list.try_fold(tables, [], fn(missing, table) {
    use index_names <- try(albedo_sqlite.rows(
      "SELECT name FROM pragma_index_list(?)",
      on: db,
      with: [sqlight.text(table)],
      expecting: names,
    ))
    use indexes <- try(
      list.try_map(index_names, fn(index) {
        albedo_sqlite.rows(
          "SELECT name FROM pragma_index_info(?) ORDER BY seqno",
          on: db,
          with: [sqlight.text(index)],
          expecting: names,
        )
      }),
    )
    use rowid <- try(albedo_sqlite.rows(
      "SELECT name FROM pragma_table_info(?) WHERE pk=1 AND upper(type)='INTEGER'",
      on: db,
      with: [sqlight.text(table)],
      expecting: names,
    ))
    let indexes = list.append(indexes, list.map(rowid, fn(column) { [column] }))
    use keys <- try(
      albedo_sqlite.rows(
        "SELECT id, \"from\" FROM pragma_foreign_key_list(?)",
        on: db,
        with: [sqlight.text(table)],
        expecting: {
          use id <- decode.field(0, decode.int)
          use column <- decode.field(1, decode.string)
          decode.success(#(id, column))
        },
      ),
    )
    let unindexed =
      list.group(keys, fn(key) { key.0 })
      |> dict.values
      |> list.map(fn(key) { set.from_list(list.map(key, fn(part) { part.1 })) })
      |> list.filter(fn(columns) {
        !list.any(indexes, fn(index) {
          set.from_list(list.take(index, set.size(columns))) == columns
        })
      })
      |> list.map(fn(columns) {
        table
        <> "."
        <> string.join(list.sort(set.to_list(columns), string.compare), "+")
      })
    Ok(list.append(missing, unindexed))
  })
}

fn try(
  result: Result(a, String),
  next: fn(a) -> Result(b, String),
) -> Result(b, String) {
  case result {
    Ok(value) -> next(value)
    Error(error) -> Error(error)
  }
}
