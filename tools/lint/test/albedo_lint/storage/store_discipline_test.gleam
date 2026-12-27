//// Parser-based tests for `albedo_store_discipline`:
//// 1. Writer lock-order deadlock check (no settings reads or locks inside
////    `store`/`storage` writer callbacks).
//// 2. SQL read/write separation (no write Marmot queries inside `reading` or
////    `snapshot`, and no pure single read Marmot queries on `query`/`writing`).

import albedo_lint/index
import albedo_lint/rules/storage/store_discipline
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "apps/albedo/src/albedo/demo/fixture.gleam"

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory with Marmot SQL files.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  // Seed SQL files for both `albedo/generated/sql/demo_sql` and
  // `albedo_ext_demo/generated/sql/ledger_sql`.
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/get_item.sql",
      "SELECT id FROM items WHERE id = ?;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/cte_read.sql",
      "WITH active AS (SELECT id FROM items) SELECT id FROM active;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/pragma_read.sql",
      "PRAGMA freelist_count;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/insert_item.sql",
      "INSERT INTO items(id) VALUES (?);",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/cte_write.sql",
      "WITH target AS (SELECT id FROM items) DELETE FROM items WHERE id IN (SELECT id FROM target);",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/pragma_write.sql",
      "PRAGMA journal_mode=WAL;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/pragma_call_write.sql",
      "PRAGMA query_only(OFF);",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/pragma_user_version.sql",
      "PRAGMA user_version;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/reindex_items.sql",
      "REINDEX items;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/select_replace.sql",
      "SELECT replace('alpha', 'a', 'b') AS label FROM items;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/unknown_verb.sql",
      "EXOTIC_COMMAND items;",
    )
  let _ =
    write_fixture(
      root,
      "apps/albedo/src/albedo/demo/sql/filter_frag.sql",
      "-- albedo: fragment\nAND id = ?",
    )
  let _ =
    write_fixture(
      root,
      "extensions/demo/src/albedo_ext_demo/ledger/sql/list_rows.sql",
      "SELECT id FROM demo_rows;",
    )
  let _ =
    write_fixture(
      root,
      "extensions/demo/src/albedo_ext_demo/ledger/sql/put_row.sql",
      "INSERT INTO demo_rows(id) VALUES (?);",
    )

  lock_order_checks(root)
  write_in_reader_checks(root)
  pure_read_on_writer_checks(root)
  twin_and_test_checks(root)
}

fn lock_order_checks(root: String) -> Nil {
  // Inline fn inside store.query / store.writing / storage.query.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  store.query(ledger, fn(_db) { settings_store.load(home, \"config.json\") })
}
",
    1,
  )
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  store.writing(ledger, fn(_db) { settings_store.with_lock(home, fn() { Ok(Nil) }) })
}
",
    1,
  )
  // `use conn <- store.query(...)` form.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  use _conn <- store.query(ledger)
  settings_store.read_capabilities(home)
}
",
    1,
  )
  // `store.query_then`: both `run` and `delivered` run on the writer.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  store.query_then(
    ledger,
    fn(_db) { settings_store.read(home, \"config.json\") },
    fn(_) { settings_store.recover(home) },
  )
}
",
    2,
  )
  // `albedo/platform/settings/settings` lock-taking functions flagged, pure ones allowed.
  check(
    root,
    daemon,
    "import albedo/platform/settings/settings
import albedo_sdk/storage
pub fn f(s, home) {
  storage.writing(s, fn(_db) { settings.observe_group(home, \"ui\", []) })
}
",
    1,
  )
  check(
    root,
    daemon,
    "import albedo/platform/settings/settings
import albedo_sdk/storage
pub fn f(s) {
  storage.query(s, fn(_db) { settings.parse_group(\"ui\") })
}
",
    0,
  )
  // `albedo_sdk/settings.load_section` inside `use db <- storage.writing(s)`.
  check(
    root,
    ext,
    "import albedo_sdk/settings
import albedo_sdk/storage
pub fn f(s, sec) {
  use _db <- storage.writing(s)
  settings.load_section(sec)
}
",
    1,
  )
  // Correct lock order: settings lock BEFORE store writer is allowed.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  settings_store.with_lock(home, fn() {
    let _ = settings_store.read(home, \"config.json\")
    store.writing(ledger, fn(_db) { Ok(Nil) })
  })
}
",
    0,
  )
  // Piped writer call with aliased settings_store.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store as ss
import albedo_sdk/store as st
pub fn f(ledger, home) {
  ledger |> st.query(fn(_db) { ss.commit(home, dict) })
}
",
    1,
  )
  // `albedo_sdk/settings_documents.with_lock` / `read` / `commit_group` flagged.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_documents
import albedo_sdk/store
pub fn f(ledger, home) {
  store.query(ledger, fn(_db) { settings_documents.with_lock(home, fn() { Ok(Nil) }) })
}
",
    1,
  )
  check(
    root,
    daemon,
    "import albedo_sdk/settings_documents
import albedo_sdk/store
pub fn f(ledger, home) {
  let _ = store.query(ledger, fn(_db) { settings_documents.read(home, \"config.json\") })
  store.writing(ledger, fn(_db) { settings_documents.commit_group(home, docs) })
}
",
    2,
  )
  // Locally bound callback in the same function/block is inspected.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  let run = fn(_db) { settings_store.with_lock(home, fn() { Ok(Nil) }) }
  store.query(ledger, run)
}
",
    1,
  )
  // Piped capture: `ledger |> store.query(_, fn(_) { ... })`.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  ledger |> store.query(_, fn(_db) { settings_store.with_lock(home, fn() { Ok(Nil) }) })
}
",
    1,
  )
  // Eager capture arguments run BEFORE the writer callback and must NOT be flagged.
  check(
    root,
    daemon,
    "import albedo_sdk/settings
import albedo_sdk/store
fn return_value(val, _db) { val }
pub fn f(ledger, home) {
  store.query(ledger, return_value(settings.sections(home), _))
}
",
    0,
  )
  // Locally shadowed unqualified imports inside a callback must NOT false-positive.
  check(
    root,
    daemon,
    "import albedo_sdk/settings_store.{load}
import albedo_sdk/store
pub fn f(ledger, home) {
  store.query(ledger, fn(_db) {
    let load = fn(_h, _f) { Ok(Nil) }
    load(home, \"config.json\")
  })
}
",
    0,
  )
}

fn write_in_reader_checks(root: String) -> Nil {
  // Direct capture inside store.reading.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.reading(ledger, demo_sql.insert_item(db: _))
}
",
    1,
  )
  // Inline callback inside store.snapshot.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.snapshot(ledger, fn(db) { demo_sql.cte_write(db:) })
}
",
    1,
  )
  // Mutating PRAGMA inside storage.reading.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/storage
pub fn f(s) {
  storage.reading(s, demo_sql.pragma_write(db: _))
}
",
    1,
  )
  // `use db <- storage.snapshot(s)` calling an extension write SQL.
  check(
    root,
    ext,
    "import albedo_ext_demo/generated/sql/ledger_sql
import albedo_sdk/storage
pub fn f(s) {
  use db <- storage.snapshot(s)
  ledger_sql.put_row(db:)
}
",
    1,
  )
  // Piped capture: `demo_sql.insert_item(db: _) |> store.reading(ledger, _)`.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  demo_sql.insert_item(db: _) |> store.reading(ledger, _)
}
",
    1,
  )
  // Mutating PRAGMA with parenthesized argument (`PRAGMA query_only(OFF)`),
  // `REINDEX t`, and unclassified SQL verbs are all flagged on readers.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.reading(ledger, demo_sql.pragma_call_write(db: _))
}
",
    1,
  )
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.reading(ledger, demo_sql.reindex_items(db: _))
}
",
    1,
  )
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.reading(ledger, demo_sql.unknown_verb(db: _))
}
",
    1,
  )
  // Read queries inside reading / snapshot are allowed, including
  // `SELECT replace(...)` and bare `PRAGMA user_version`.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  let _ = store.reading(ledger, demo_sql.get_item(db: _))
  let _ = store.reading(ledger, demo_sql.pragma_read(db: _))
  let _ = store.reading(ledger, demo_sql.pragma_user_version(db: _))
  let _ = store.reading(ledger, demo_sql.select_replace(db: _))
  store.snapshot(ledger, fn(db) {
    let _ = demo_sql.get_item(db:)
    demo_sql.cte_read(db:)
  })
}
",
    0,
  )
}

fn pure_read_on_writer_checks(root: String) -> Nil {
  // Pure single read inside inline fn on store.query.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  store.query(ledger, fn(db) { demo_sql.get_item(db:) })
}
",
    1,
  )
  // Pure single read with pure result/albedo_sqlite transforms on store.writing.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/result
pub fn f(ledger) {
  store.writing(ledger, fn(db) {
    demo_sql.get_item(db:)
    |> albedo_sqlite.first(missing: \"none\")
    |> result.map(fn(x) { x })
  })
}
",
    1,
  )
  // Direct capture and direct function reference on storage.writing / query.
  check(
    root,
    ext,
    "import albedo_ext_demo/generated/sql/ledger_sql
import albedo_sdk/storage
pub fn f(s) {
  storage.writing(s, ledger_sql.list_rows(db: _))
}
",
    1,
  )
  check(
    root,
    ext,
    "import albedo_ext_demo/generated/sql/ledger_sql
import albedo_sdk/storage
pub fn f(s) {
  storage.query(s, ledger_sql.list_rows)
}
",
    1,
  )
  // `SELECT replace(...)` and bare `PRAGMA user_version` classify as reads,
  // so running them alone on the shared writer is flagged.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  let _ = store.query(ledger, demo_sql.select_replace(db: _))
  store.query(ledger, demo_sql.pragma_user_version(db: _))
}
",
    2,
  )
  // `use db <- store.query(ledger)` with a single read.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  use db <- store.query(ledger)
  demo_sql.cte_read(db:)
}
",
    1,
  )
  // Allowed on writer: write query, read+write, transaction, after_commit,
  // or a helper that might write.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  let _ = store.writing(ledger, demo_sql.insert_item(db: _))
  let _ = store.query(ledger, fn(db) {
    let _ = demo_sql.get_item(db:)
    demo_sql.insert_item(db:)
  })
  let _ = store.query(ledger, fn(db) {
    store.transaction(db, fn() { demo_sql.get_item(db:) })
  })
  let _ = store.query(ledger, fn(db) {
    store.after_commit(db, fn() { Nil })
    demo_sql.get_item(db:)
  })
  store.query(ledger, fn(db) {
    let _ = helper_may_write(db)
    demo_sql.get_item(db:)
  })
}
fn helper_may_write(_db) { Nil }
",
    0,
  )
  // Fragment SQL does not trigger false positives on writer or reader.
  check(
    root,
    daemon,
    "import albedo/generated/sql/demo_sql
import albedo_sdk/store
pub fn f(ledger) {
  let _ = store.reading(ledger, fn(db) { demo_sql.filter_frag(db:) })
  store.query(ledger, fn(db) { demo_sql.filter_frag(db:) })
}
",
    0,
  )
}

fn twin_and_test_checks(root: String) -> Nil {
  let violation =
    "import albedo_sdk/settings_store
import albedo_sdk/store
pub fn f(ledger, home) {
  store.query(ledger, fn(_db) { settings_store.load(home, \"config.json\") })
}
"
  // Test file alone is exempt.
  check(root, "apps/albedo/test/albedo/demo/fixture_test.gleam", violation, 0)
  // Identical twin in test/ never hides a src/ finding.
  let test_file =
    write_fixture(
      root,
      "apps/albedo/test/albedo/demo/fixture_test.gleam",
      violation,
    )
  let src_file = write_fixture(root, daemon, violation)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(violation)
  let errors =
    rule.run_on_module(store_discipline.rule(indexed), module, violation)
  let assert Ok(_) = simplifile.delete(test_file)
  let assert Ok(_) = simplifile.delete(src_file)
  assert_count(daemon, errors, 1)
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(store_discipline.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn write_fixture(root: String, path: String, source: String) -> String {
  case string.split(path, "/") {
    [workspace, package, ..]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> package <> "\"\n",
        )
      Nil
    }
    _ -> Nil
  }
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  file
}

fn assert_count(path: String, errors: List(rule.RuleError), count: Int) -> Nil {
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}
