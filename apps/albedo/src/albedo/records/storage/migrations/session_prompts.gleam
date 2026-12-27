//// Moves each session's known and pinned prompt out of `sessions` into
//// `session_prompts`, so the small updates every turn makes to a session row
//// no longer rewrite the prompt blobs stored beside them.

import albedo/generated/sql/records/storage/migrations/session_prompts/legacy_sql
import albedo/generated/sql/records/storage/migrations/session_prompts_sql
import albedo_sdk/store
import albedo_sqlite/schema
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

type PageStatement =
  fn(sqlight.Connection, String, String) -> Result(Nil, String)

type LegacyColumn {
  LegacyColumn(
    name: String,
    drop: fn(sqlight.Connection) -> Result(Nil, String),
  )
}

fn legacy_columns() -> List(LegacyColumn) {
  [
    LegacyColumn("known_instructions", legacy_sql.drop_known_instructions),
    LegacyColumn("known_context", legacy_sql.drop_known_context),
    LegacyColumn("known_tools", legacy_sql.drop_known_tools),
    LegacyColumn("pinned_instructions", legacy_sql.drop_pinned_instructions),
    LegacyColumn("pinned_context", legacy_sql.drop_pinned_context),
    LegacyColumn("pinned_head", legacy_sql.drop_pinned_head),
  ]
}

/// Copies the legacy columns 16 sessions per transaction, clearing each copied
/// row in the same commit, then drops the columns. An interrupted run starts
/// over and finds only the rows it had not cleared. A value found in a legacy
/// column replaces the table's: only a daemon from before this upgrade writes
/// there.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  use present <- result.try(
    store.query(ledger, schema.column_names(db: _, table_name: "sessions")),
  )
  let legacy =
    legacy_columns()
    |> list.filter(fn(column) { list.contains(present, column.name) })
  use <- bool.guard(legacy == [], Ok(Nil))
  let names = list.map(legacy, fn(column) { column.name })
  let assignments =
    list.map(names, legacy_sql.clear_column(column: _)) |> string.join(", ")
  let columns = string.join(names, ", ")
  let clear_page = fn(db, after, through) {
    legacy_sql.clear_page(db:, after:, through:, assignments:, columns:)
  }
  use _ <- result.try(pages(
    ledger,
    list.append(copies(present), [clear_page]),
    "",
  ))
  store.query(ledger, fn(db) {
    store.transaction(db, fn() {
      list.try_each(legacy, fn(column) { column.drop(db) })
    })
  })
}

/// Select the statements whose historical columns exist on this home.
fn copies(present: List(String)) -> List(PageStatement) {
  let has = list.contains(present, _)
  let known = case
    has("known_instructions") && has("known_context") && has("known_tools")
  {
    True -> Some(legacy_sql.copy_known)
    False -> None
  }
  let pinned = case
    has("pinned_instructions") && has("pinned_context"),
    has("pinned_head")
  {
    True, True -> Some(legacy_sql.copy_pinned)
    True, False -> Some(legacy_sql.copy_pinned_without_head)
    False, _ -> None
  }
  option.values([known, pinned])
}

fn pages(
  ledger: store.Store,
  statements: List(PageStatement),
  after: String,
) -> Result(Nil, String) {
  use page <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() { copy_page_in(db, statements, after) })
    }),
  )
  case page {
    None -> Ok(Nil)
    Some(last) -> pages(ledger, statements, last)
  }
}

fn copy_page_in(
  db: sqlight.Connection,
  statements: List(PageStatement),
  after: String,
) -> Result(Option(String), String) {
  use ends <- result.try(session_prompts_sql.page_end(db:, after:))
  case ends {
    [] -> Ok(None)
    [last, ..] ->
      list.try_each(statements, fn(statement) { statement(db, after, last) })
      |> result.replace(Some(last))
  }
}
