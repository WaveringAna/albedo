//// Parses fixture extensions to check the storage handle and table
//// declaration rules: SQL text recognition, declared tables read from
//// `pub const tables`, SQL that names a core table, and the refusal of host-only `sdk/storage` functions such as `storage.new`
//// and `storage.ledger`.

import albedo_lint/index
import albedo_lint/rules/storage/extension_raw_store
import albedo_lint/rules/storage/table_ownership
import albedo_lint/sql.{Drop, Read, Write}
import argv
import glance
import gleam/bit_array
import gleam/int
import gleam/io
import gleam/list
import gleam/order
import gleam/string
import glinter/rule
import simplifile

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  // The index reads a workspace package's sources once it has a manifest.
  write(
    root,
    "packages/albedo_rolling/gleam.toml",
    "name = \"albedo_rolling\"\n",
  )
  write(
    root,
    "packages/albedo_models_dev/gleam.toml",
    "name = \"albedo_models_dev\"\n",
  )

  let sql_root = root <> "/query-sources"
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger/sql/schema.sql",
    "CREATE TABLE alpha_private (id INTEGER);",
  )
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger.gleam",
    "pub const tables = [\"alpha_private\"]",
  )
  write(
    sql_root,
    "src/albedo_ext_alpha/ledger/sql/read.sql",
    "SELECT * FROM alpha_private;",
  )
  let wrong_owner = "src/albedo_ext_beta/ledger/sql/read.sql"
  write(sql_root, wrong_owner, "SELECT * FROM alpha_private;")
  let retired = "src/albedo_ext_rolling/migrations/observation/sql/"
  write(
    sql_root,
    retired <> "drop.sql",
    "DROP TABLE IF EXISTS rolling_compaction_observation;",
  )
  write(
    sql_root,
    retired <> "read.sql",
    "SELECT * FROM rolling_compaction_observation;",
  )
  index.scoped(sql_root, fn(index) {
    let errors = table_ownership.sql_source_errors(index)
    assert !list.any(errors, fn(finding) { finding.0 == retired <> "drop.sql" })
    assert list.any(errors, fn(finding) { finding.0 == retired <> "read.sql" })

    assert list.any(errors, fn(finding) {
      finding.0 == wrong_owner
      && rule.error_message(finding.1)
      == "alpha_private belongs to the alpha extension"
    })
    assert !list.any(errors, fn(finding) {
      finding.0 == "src/albedo_ext_alpha/ledger/sql/read.sql"
    })
  })

  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "pub fn controls() { [\"commit;\", \"-- done\\ncommit\", \"vacuum into 'backup'\", \"vacuum into ?\", \"/* backup */ vacuum\", \"savepoint inner\", \"-- done\\nrelease inner\", \"release savepoint inner\"] }",
    8,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "pub fn labels() { [\"commit\", \"vacuum\", \"vacuum cleaner\", \"release notes\", \"release the lock after the request\"] }",
    0,
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "pub fn load() { \"SELECT id FROM sessions\" }",
    1,
  )
  check_at_errors(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "import albedo_sqlite as db\npub fn raw_script() { db.exec }",
    [
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "db.exec",
      ),
    ],
  )
  check_at_errors(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "import albedo_sqlite.{run_native as raw}\npub fn raw_run() { raw }",
    [
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "raw",
      ),
    ],
  )
  check_at_errors(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "import albedo_sqlite/schema\nimport albedo_sqlite/statement.{prepare as raw_prepare}\npub fn raw_alter() { schema.add_columns }\npub fn raw_statement() { raw_prepare }",
    [
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "schema.add_columns",
      ),
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "raw_prepare",
      ),
    ],
  )
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/generated/sql/probe.gleam",
    "import albedo_sqlite\npub fn load(db) { albedo_sqlite.exec(\"PRAGMA query_only=ON\", db) }",
    0,
  )
  // Raw SQLite execution inside `assert ... as` messages and constants is
  // caught via `expressions.in_module`.
  check_at_errors(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/storage/probe.gleam",
    "import sqlight\npub fn check_assert(ok, db) { assert ok as { let _ = sqlight.exec(\"PRAGMA user_version\", db)\n \"failed\" } }",
    [
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "sqlight.exec",
      ),
      #(
        "Move embedded SQL to its owner-local Marmot source.",
        "\"PRAGMA user_version\"",
      ),
    ],
  )
  // `albedo/records/transfer/codec` may call `albedo_sqlite/statement.prepare`, but an
  // identical twin outside `albedo/records/transfer/codec` must still be flagged.
  check_at(
    root,
    table_ownership.runtime_sql_rule,
    "src/albedo/records/transfer/codec.gleam",
    "import albedo_sqlite/statement\npub fn prep() { statement.prepare }",
    0,
  )
  check_with_errors(
    root,
    table_ownership.runtime_sql_rule,
    [
      #(
        "src/albedo/records/transfer/codec.gleam",
        "import albedo_sqlite/statement\npub fn prep() { statement.prepare }",
      ),
    ],
    "src/albedo/records/storage/twin_codec.gleam",
    "import albedo_sqlite/statement\npub fn prep() { statement.prepare }",
    [
      #(
        "Call an owner-local Marmot operation instead of raw SQLite execution.",
        "statement.prepare",
      ),
    ],
  )

  // SQL text: common table expressions, trigger `UPDATE OF`, and prose.
  let assert [#("items", Read), #("other", Read)] =
    sql.statement_uses(
      "WITH recent AS (SELECT id FROM items) SELECT * FROM recent JOIN other ON 1",
    )
  let assert [#("workspace_links", Write), #("link_revision_clock", Write)] =
    sql.statement_uses(
      "CREATE TRIGGER t AFTER UPDATE OF grp ON workspace_links BEGIN UPDATE link_revision_clock SET value=1; END",
    )
  let assert [#("sessions", Write)] =
    sql.statement_uses("BEGIN; DELETE FROM sessions; COMMIT;")
  let assert [#("sessions", Write)] =
    sql.statement_uses("CREATE INDEX IF NOT EXISTS main.begin ON sessions(id)")
  let assert [#("sessions", Write)] =
    sql.statement_uses(
      "CREATE TRIGGER begin AFTER INSERT ON sessions BEGIN SELECT 1; END;",
    )
  let assert [] = sql.statement_uses("could not read from disk")
  // A foreign key links to a core table without using it.
  let assert [#("alpha_items", Write)] =
    sql.statement_uses(
      "CREATE TABLE alpha_items(session TEXT REFERENCES sessions(id))",
    )
  let assert [#("items", Write)] =
    sql.statement_uses("CREATE TABLE IF NOT EXISTS items(id)")

  // Quoted identifiers name tables in every SQLite quoting style.
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT id FROM \"sessions\"")
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT id FROM `sessions` WHERE 1")
  let assert [#("sessions", Write)] =
    sql.statement_uses("DELETE FROM [sessions] WHERE id = ?")
  let assert [#("odd name", Write)] =
    sql.statement_uses("UPDATE \"Odd Name\" SET a = 1")
  // Every source of a comma-separated FROM list, aliased or not.
  let assert [#("own", Read), #("sessions", Read)] =
    sql.statement_uses("SELECT * FROM own, sessions")
  let assert [#("own", Read), #("sessions", Read), #("mail", Read)] =
    sql.statement_uses(
      "SELECT * FROM own AS o, sessions s, \"mail\" WHERE o.id = s.id",
    )
  let assert [#("sessions", Read), #("mail", Read)] =
    sql.statement_uses("SELECT * FROM (SELECT 1) AS a, sessions JOIN mail ON 1")
  let assert [#("json_each", Read), #("sessions", Read)] =
    sql.statement_uses("SELECT * FROM json_each(?) AS j, sessions WHERE 1")
  // A statement may start with a comment, and a comment names nothing.
  let assert [#("own", Read)] = sql.statement_uses("/* x */ SELECT * FROM own")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "-- from ghost\nSELECT * FROM own /* JOIN ghost */ -- , ghost",
    )
  let assert [] = sql.statement_uses("/* SELECT * FROM own */")
  // A string literal is text, not SQL.
  let assert [#("own", Read)] =
    sql.statement_uses("SELECT 'from ghost' FROM own")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "SELECT 'it''s from ghost' FROM own WHERE a = 'join ghost'",
    )
  // Schema-qualified names name the table.
  let assert [#("items", Read), #("sessions", Read)] =
    sql.statement_uses(
      "SELECT * FROM main.items JOIN \"main\".\"sessions\" ON 1",
    )
  let assert [#("items", Write)] =
    sql.statement_uses("INSERT OR REPLACE INTO temp.items VALUES (1)")
  // Comparisons and upserts are not table keywords.
  let assert [#("own", Read)] =
    sql.statement_uses("SELECT * FROM own WHERE a IS NOT DISTINCT FROM b")
  let assert [#("own", Write)] =
    sql.statement_uses(
      "INSERT INTO own(id) VALUES (?) ON CONFLICT(id) DO UPDATE SET id = 1",
    )

  // A common table expression is local to its WITH clause's statement.
  let assert [#("sessions", Read)] =
    sql.statement_uses("SELECT * FROM sessions AS (s)")
  let assert [] =
    sql.statement_uses("WITH recent(id) AS (SELECT 1) SELECT * FROM recent")
  let assert [#("own", Read)] =
    sql.statement_uses(
      "WITH RECURSIVE a AS (SELECT 1), b(x, y) AS MATERIALIZED (SELECT * FROM own) SELECT * FROM a JOIN b ON 1",
    )
  let assert [#("recent", Read)] =
    sql.statement_uses(
      "WITH recent AS (SELECT 1) SELECT * FROM recent; SELECT * FROM recent",
    )
  let assert [#("recent", Read)] =
    sql.statement_uses("SELECT x AS (y) FROM recent")

  // A statement writes the target of INSERT, REPLACE, UPDATE, DELETE, and
  // CREATE, ALTER, or DROP TABLE, and reads every other source.
  let assert [#("own", Write), #("sessions", Read)] =
    sql.statement_uses(
      "INSERT OR REPLACE INTO own(id) SELECT id FROM sessions WHERE 1",
    )
  let assert [#("sessions", Write), #("own", Read)] =
    sql.statement_uses(
      "DELETE FROM sessions WHERE id IN (SELECT session FROM own)",
    )
  let assert [#("sessions", Write), #("mail", Read)] =
    sql.statement_uses(
      "UPDATE OR IGNORE main.sessions SET a = 1 WHERE EXISTS (SELECT 1 FROM mail)",
    )
  let assert [#("sessions", Write)] =
    sql.statement_uses("REPLACE INTO \"sessions\" VALUES (1)")
  let assert [#("sessions", Write)] =
    sql.statement_uses("ALTER TABLE sessions ADD COLUMN a TEXT")
  let assert [#("sessions", Drop)] =
    sql.statement_uses("DROP TABLE IF EXISTS sessions")
  let assert [#("own", Write), #("sessions", Read)] =
    sql.statement_uses(
      "CREATE TABLE IF NOT EXISTS own AS SELECT * FROM sessions JOIN sessions ON 1",
    )
  let assert [#("own", Read), #("sessions", Read)] =
    sql.statement_uses(
      "SELECT * FROM own WHERE NOT EXISTS (SELECT 1 FROM sessions)",
    )
  // A WITH name hides only an unqualified read: never a write target or a
  // schema-qualified table.
  let assert [#("sessions", Write)] =
    sql.statement_uses("WITH sessions AS (SELECT 1) DELETE FROM main.sessions")
  let assert [#("sessions", Write)] =
    sql.statement_uses(
      "WITH sessions AS (SELECT 1) INSERT INTO sessions SELECT * FROM sessions",
    )
  let assert [#("sessions", Read)] =
    sql.statement_uses(
      "WITH sessions AS (SELECT 1) SELECT * FROM main.sessions",
    )
  let assert [] =
    sql.statement_uses("WITH sessions AS (SELECT 1) SELECT * FROM sessions")
  // SQLite reads a single-quoted string where a table belongs as its name.
  let assert [#("sessions", Write)] =
    sql.statement_uses("DELETE FROM 'sessions' WHERE id = 'x'")
  let assert [#("sessions", Write)] =
    sql.statement_uses("UPDATE 'Sessions' SET a = 'from ghost'")
  let assert [#("sessions", Write)] =
    sql.statement_uses("REPLACE INTO 'sessions' VALUES ('into ghost')")
  let assert [#("x", Write), #("y", Read)] =
    sql.statement_uses("INSERT INTO 'x' SELECT * FROM 'y' JOIN 'main'.'y' ON 1")

  let alpha = root <> "/src/albedo_ext_alpha"
  let assert Ok(_) = simplifile.create_directory_all(alpha)
  let assert Ok(_) =
    simplifile.write(
      alpha <> "/extension.gleam",
      "pub const tables: List(String) = [\"alpha_items\", \"alpha_notes\"]",
    )
  use indexed <- index.scoped(root)
  let assert ["alpha_items", "alpha_notes"] =
    index.declared_by(indexed, "alpha")
  let assert [] = index.declared_by(indexed, "beta")

  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM alpha_items JOIN beta_things ON 1\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db, x) { storage.rows(db, \"SELECT a FROM \" <> \"alpha_items WHERE \" <> x, [], d) }",
    0,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db, x) { storage.rows(db, \"SELECT a FROM \" <> x <> \" JOIN ghost ON 1\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS alpha_items(id); CREATE TABLE IF NOT EXISTS alpha_extra(id);\"",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn clean(db, s) { storage.run(db, \"DELETE FROM alpha_notes; DELETE FROM other\", []) }\npub fn grow(db) { storage.exec(db, \"ALTER TABLE ghost ADD COLUMN added TEXT\") }",
    2,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT name FROM sqlite_master; SELECT value FROM json_each(?)\", [], d) }\npub fn say() { \"we could not read from the ledger\" }",
    0,
  )
  // An extension's SQL names no core table, to read it or to write it: it
  // reaches core tables through typed core or SDK operations.
  check(
    root,
    table_ownership.rule,
    "delta/extension.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS delta_items(id)\"\npub const tables = [\"delta_items\"]",
    0,
  )
  check_errors(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM delta_items JOIN sessions ON 1 WHERE EXISTS (SELECT 1 FROM session_family)\", [], d) }\npub fn copy(db) { storage.run(db, \"INSERT INTO delta_items SELECT id FROM sessions\", []) }",
    [
      #(
        "sessions is not a table the delta extension declares",
        "\"SELECT * FROM delta_items JOIN sessions ON 1 WHERE EXISTS (SELECT 1 FROM session_family)\"",
      ),
      #(
        "session_family is not a table the delta extension declares",
        "\"SELECT * FROM delta_items JOIN sessions ON 1 WHERE EXISTS (SELECT 1 FROM session_family)\"",
      ),
      #(
        "sessions is not a table the delta extension declares",
        "\"INSERT INTO delta_items SELECT id FROM sessions\"",
      ),
    ],
  )
  check_errors(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn add(db) { storage.run(db, \"INSERT INTO sessions(id) VALUES (?)\", []) }\npub fn drop(db) { storage.run(db, \"DELETE FROM session_family WHERE child = ?\", []) }\npub fn set(db) { storage.run(db, \"UPDATE sessions SET a = 1\", []) }",
    [
      #(
        "sessions is not a table the delta extension declares",
        "\"INSERT INTO sessions(id) VALUES (?)\"",
      ),
      #(
        "session_family is not a table the delta extension declares",
        "\"DELETE FROM session_family WHERE child = ?\"",
      ),
      #(
        "sessions is not a table the delta extension declares",
        "\"UPDATE sessions SET a = 1\"",
      ),
    ],
  )
  check_errors(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn clean(db, s) { storage.run(db, \"DELETE FROM sessions\", []) }\npub fn grow(db) { storage.exec(db, \"ALTER TABLE session_family ADD COLUMN added TEXT\") }\npub fn drop(db) { storage.exec(db, \"DROP TABLE sessions\") }",
    [
      #(
        "sessions is not a table the delta extension declares",
        "\"DELETE FROM sessions\"",
      ),
      #(
        "session_family is not a table the delta extension declares",
        "\"ALTER TABLE session_family ADD COLUMN added TEXT\"",
      ),
      #(
        "sessions is not a table the delta extension declares",
        "\"DROP TABLE sessions\"",
      ),
    ],
  )
  // A WITH name or a quoted name does not hide a core table.
  check_errors(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn go(db) { storage.run(db, \"WITH sessions AS (SELECT 1) DELETE FROM main.sessions\", []) }\npub fn drop(db) { storage.run(db, \"DELETE FROM 'session_family'\", []) }",
    [
      #(
        "sessions is not a table the delta extension declares",
        "\"WITH sessions AS (SELECT 1) DELETE FROM main.sessions\"",
      ),
      #(
        "session_family is not a table the delta extension declares",
        "\"DELETE FROM 'session_family'\"",
      ),
    ],
  )
  check(
    root,
    table_ownership.rule,
    "delta/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM mail\", [], d) }",
    1,
  )
  // `tables` lists only tables the extension creates, so it never makes a
  // core table one the extension's SQL may name.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"sessions\"]",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema_of("alpha", "alpha_items")],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"alpha_items\"]",
    1,
  )
  // An extension directory shares its declarations, so any of its modules
  // may create a table another declares.
  check_with(
    root,
    table_ownership.rule,
    [schema_of("delta", "delta_items")],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"delta_items\"]",
    0,
  )
  // Adopted shared-schema exception allows links to declare workspace_links
  // without owning its CREATE TABLE, while unrelated extensions cannot.
  check_with(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_links/ledger.gleam",
    "pub const tables = [\"workspace_links\"]",
    0,
  )
  check_with_errors(
    root,
    table_ownership.rule,
    [],
    "src/albedo_ext_delta/extension.gleam",
    "pub const tables = [\"workspace_links\"]",
    [
      #(
        "workspace_links is not a table the delta extension creates",
        "\"workspace_links\"",
      ),
    ],
  )

  // Core code is not limited to an extension's declarations.
  check_at(
    root,
    table_ownership.rule,
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM sessions\", [], d) }",
    0,
  )

  // SQL in an SDK module names no table core creates, to read it or to
  // write it, a virtual table included: it calls core's operations instead.
  let core = #(
    "src/albedo/session/ledger.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS core_rows(id); CREATE VIRTUAL TABLE core_text USING fts5(t)\"",
  )
  check_with_errors(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM core_rows JOIN core_text ON 1\", [], d) }",
    [
      #(
        "core_rows is a core table",
        "\"SELECT * FROM core_rows JOIN core_text ON 1\"",
      ),
      #(
        "core_text is a core table",
        "\"SELECT * FROM core_rows JOIN core_text ON 1\"",
      ),
    ],
  )
  check_with_errors(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "pub fn clean(db, s) { sqlite.run(db, \"DELETE FROM core_rows\", []) }\npub fn g(db) { sqlite.exec(db, \"ALTER TABLE core_rows ADD COLUMN added TEXT\") }\npub fn set(db) { sqlite.run(db, \"UPDATE core_rows SET a = 1\", []) }",
    [
      #("core_rows is a core table", "\"DELETE FROM core_rows\""),
      #(
        "core_rows is a core table",
        "\"ALTER TABLE core_rows ADD COLUMN added TEXT\"",
      ),
      #("core_rows is a core table", "\"UPDATE core_rows SET a = 1\""),
    ],
  )
  // Core's schema is found however it is spelled: a quoted name, a line
  // break after TABLE, a schema prefix, or a TEMP table.
  let spelled = #(
    "src/albedo/session/spelled.gleam",
    "const a = \"CREATE TABLE \\\"quoted_rows\\\"(id)\"\nconst b = \"create table\nbroken_rows (id)\"\nconst c = \"CREATE TEMP TABLE IF NOT EXISTS main.prefixed_rows(id)\"",
  )
  check_with_errors(
    root,
    table_ownership.rule,
    [spelled],
    "src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM quoted_rows JOIN broken_rows ON 1 JOIN prefixed_rows ON 1\", [], d) }",
    [
      #(
        "quoted_rows is a core table",
        "\"SELECT * FROM quoted_rows JOIN broken_rows ON 1 JOIN prefixed_rows ON 1\"",
      ),
      #(
        "broken_rows is a core table",
        "\"SELECT * FROM quoted_rows JOIN broken_rows ON 1 JOIN prefixed_rows ON 1\"",
      ),
      #(
        "prefixed_rows is a core table",
        "\"SELECT * FROM quoted_rows JOIN broken_rows ON 1 JOIN prefixed_rows ON 1\"",
      ),
    ],
  )
  // A table name kept in a string constant is read through the chain.
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "const table = \"core_rows\"\npub fn read(db) { sqlite.rows(db, \"SELECT * FROM \" <> table, [], d) }",
    1,
  )
  // A constant built from another constant is read as well.
  check_with(
    root,
    table_ownership.rule,
    [core],
    "src/albedo_sdk/rows.gleam",
    "const table = \"core_rows\"\nconst from = \"FROM \" <> table\npub fn again(db) { sqlite.rows(db, \"SELECT * \" <> from, [], d) }",
    1,
  )
  // The check follows the SDK's module names into a workspace package.
  check_with(
    root,
    table_ownership.rule,
    [core, #("packages/albedo_sdk/gleam.toml", "name = \"albedo_sdk\"\n")],
    "packages/albedo_sdk/src/albedo_sdk/rows.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM core_rows\", [], d) }",
    1,
  )
  // The SDK's own tables, tables only a test creates, and a core table's
  // name in text that is not SQL stay open to it.
  check_with(
    root,
    table_ownership.rule,
    [
      core,
      #(
        "test/daemon/rows_test.gleam",
        "const schema = \"CREATE TABLE test_rows(id)\"",
      ),
    ],
    "src/albedo_sdk/rows.gleam",
    "const schema = \"CREATE TABLE IF NOT EXISTS sdk_rows(id)\"\npub fn read(db) { sqlite.rows(db, \"SELECT * FROM sdk_rows JOIN test_rows ON 1\", [], d) }\npub fn name() { \"core_rows\" }",
    0,
  )

  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/store\npub fn go(s: store.Store) { s }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.ledger(s) }",
    1,
  )
  // The shared store does not leak through the handle, under an alias, as
  // a function reference, or imported unqualified.
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage as scoped\npub fn go(s) { list.map(s, scoped.ledger) }",
    [#("storage.ledger gives an extension the shared store", "scoped.ledger")],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{ledger}\npub fn go(s) { list.map(s, ledger) }",
    [
      #(
        "storage.ledger gives an extension the shared store",
        "import albedo_sdk/storage.{ledger}",
      ),
    ],
  )
  // Only the host builds a host handle or sets a handle's capabilities.
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s, store) { #(storage.host(store), storage.declare(s, [])) }",
    [
      #("storage.host builds a storage handle outside the host", "storage.host"),
      #(
        "storage.declare sets a handle's capabilities outside the host",
        "storage.declare",
      ),
    ],
  )
  // The operations over core's tables run without the SDK's capability
  // checks, so only the host and the SDK reach them.
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{core as tables}\npub fn go(s) { tables(s).family.member }",
    [
      #(
        "storage.core builds a storage handle outside the host",
        "import albedo_sdk/storage.{core as tables}",
      ),
    ],
  )
  // The SDK readers that take a raw connection read any session's data
  // with no handle to check, so extension code may not use them, under any
  // alias, imported unqualified, or as a value. Their handle-taking
  // neighbours stay open.
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/images as imgs\npub fn go(s, db) { storage.snapshot(s, fn(db) { imgs.read_in(s, db, \"h\") }) }",
    [
      #(
        "albedo_sdk/images.read_in reads a session's stored data through a raw connection",
        "imgs.read_in",
      ),
    ],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/images.{store_images}\nimport albedo_sdk/request_history\npub fn go(db, s) { #(store_images, request_history.last_turn(s, \"b\")) }",
    [
      #(
        "albedo_sdk/images.store_images reads a session's stored data through a raw connection",
        "import albedo_sdk/images.{store_images}",
      ),
    ],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/history\nimport albedo_sdk/follow\nimport albedo_sdk/images\npub fn go(db, s) { #(follow.apply, images.insert, history.get(s, \"b\")) }",
    [
      #(
        "albedo_sdk/follow.apply reads a session's stored data through a raw connection",
        "follow.apply",
      ),
      #(
        "albedo_sdk/images.insert reads a session's stored data through a raw connection",
        "images.insert",
      ),
    ],
  )
  // Internal and generated SDK modules and host-only SDK entry points stay
  // blocked in extension code.
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/core_tables\nimport albedo_sdk/extension/grants\nimport albedo_sdk/oauth_flows\nimport albedo_sdk/helper_trace\nimport albedo_sdk/observation\nimport albedo_sdk/published_defaults\nimport albedo_sdk/settings_documents\nimport albedo_sdk/generated/sql/links_sql\npub fn go(a, b, c, d, e, f, g, h) { #(a, b, c, d, e, f, g, h) }",
    [
      #(
        "albedo_sdk/core_tables is internal to the daemon host",
        "import albedo_sdk/core_tables",
      ),
      #(
        "albedo_sdk/extension/grants is internal to the daemon host",
        "import albedo_sdk/extension/grants",
      ),
      #(
        "albedo_sdk/oauth_flows is internal to the daemon host",
        "import albedo_sdk/oauth_flows",
      ),
      #(
        "albedo_sdk/helper_trace is internal to the daemon host",
        "import albedo_sdk/helper_trace",
      ),
      #(
        "albedo_sdk/observation is internal to the daemon host",
        "import albedo_sdk/observation",
      ),
      #(
        "albedo_sdk/published_defaults is internal to the daemon host",
        "import albedo_sdk/published_defaults",
      ),
      #(
        "albedo_sdk/settings_documents is internal to the daemon host",
        "import albedo_sdk/settings_documents",
      ),
      #(
        "albedo_sdk/generated/sql/links_sql is internal to the daemon host",
        "import albedo_sdk/generated/sql/links_sql",
      ),
    ],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension\nimport albedo_sdk/peers\nimport albedo_sdk/host_resources\nimport albedo_sdk/migration\nimport albedo_sdk/credential_store\nimport albedo_sdk/settings_store\nimport albedo_sdk/storage\npub fn go() { #(extension.transfers, extension.rename_session_choices, extension.session_searches, extension.scoped_tool, extension.owned_value, extension.preparation_owner, extension.route_upstream, extension.bind_model, peers.start, peers.empty, peers.denied, peers.scope, peers.retain, host_resources.install, migration.back_up, credential_store.migrate, credential_store.mcp, settings_store.recover, settings_store.load, settings_store.commit, settings_store.with_lock, storage.require_host) }",
    [
      #(
        "albedo_sdk/extension.transfers is reserved for the host",
        "extension.transfers",
      ),
      #(
        "albedo_sdk/extension.rename_session_choices is reserved for the host",
        "extension.rename_session_choices",
      ),
      #(
        "albedo_sdk/extension.session_searches is reserved for the host",
        "extension.session_searches",
      ),
      #(
        "albedo_sdk/extension.scoped_tool is reserved for the host",
        "extension.scoped_tool",
      ),
      #(
        "albedo_sdk/extension.owned_value is reserved for the host",
        "extension.owned_value",
      ),
      #(
        "albedo_sdk/extension.preparation_owner is reserved for the host",
        "extension.preparation_owner",
      ),
      #(
        "albedo_sdk/extension.route_upstream is reserved for the host",
        "extension.route_upstream",
      ),
      #(
        "albedo_sdk/extension.bind_model is reserved for the host",
        "extension.bind_model",
      ),
      #("albedo_sdk/peers.start is reserved for the host", "peers.start"),
      #("albedo_sdk/peers.empty is reserved for the host", "peers.empty"),
      #("albedo_sdk/peers.denied is reserved for the host", "peers.denied"),
      #("albedo_sdk/peers.scope is reserved for the host", "peers.scope"),
      #("albedo_sdk/peers.retain is reserved for the host", "peers.retain"),
      #(
        "albedo_sdk/host_resources.install is reserved for the host",
        "host_resources.install",
      ),
      #(
        "albedo_sdk/migration.back_up is reserved for the host",
        "migration.back_up",
      ),
      #(
        "albedo_sdk/credential_store.migrate is reserved for the host",
        "credential_store.migrate",
      ),
      #(
        "albedo_sdk/credential_store.mcp is reserved for the host",
        "credential_store.mcp",
      ),
      #(
        "albedo_sdk/settings_store.recover is reserved for the host",
        "settings_store.recover",
      ),
      #(
        "albedo_sdk/settings_store.load is reserved for the host",
        "settings_store.load",
      ),
      #(
        "albedo_sdk/settings_store.commit is reserved for the host",
        "settings_store.commit",
      ),
      #(
        "albedo_sdk/settings_store.with_lock is reserved for the host",
        "settings_store.with_lock",
      ),
      #(
        "storage.require_host builds a storage handle outside the host",
        "storage.require_host",
      ),
    ],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension.{invoke}\npub fn go() { invoke }",
    [
      #(
        "albedo_sdk/extension.invoke is reserved for the host",
        "import albedo_sdk/extension.{invoke}",
      ),
    ],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension.{gate_host}\npub fn go() { gate_host }",
    [
      #(
        "albedo_sdk/extension.gate_host is reserved for the host",
        "import albedo_sdk/extension.{gate_host}",
      ),
    ],
  )
  // Every module under albedo_sdk/extension/ is the host's, one added later
  // included, however an extension or a shared library imports it.
  list.each(
    [
      "authority", "conflicts", "dispatch", "grants", "installer", "models",
      "plugins", "added_later",
    ],
    fn(name) {
      let path = "albedo_sdk/extension/" <> name
      let refused = path <> " is internal to the daemon host"
      list.each(
        [
          #("import " <> path, "\npub fn go() { " <> name <> ".run }"),
          #("import " <> path <> " as sdk", "\npub fn go() { sdk.run }"),
          #("import " <> path <> ".{run}", "\npub fn go() { run }"),
        ],
        fn(written) {
          let #(imported, body) = written
          check_errors(
            root,
            extension_raw_store.rule,
            "alpha/raw.gleam",
            imported <> body,
            [#(refused, imported)],
          )
        },
      )
      check_at(
        root,
        extension_raw_store.rule,
        "packages/albedo_rolling/src/albedo_rolling.gleam",
        "import " <> path <> "\npub fn go() { " <> name <> ".run }",
        1,
      )
    },
  )
  // The declarations and helpers beside the host's modules stay open.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension.{type Daemon, Extension}\npub fn go(listing, info, effort) { #(Extension, extension.ToolPlugin, extension.empty, extension.owned, extension.preparer, extension.runtime_owner, extension.listed(\"alpha\", listing), extension.served_model, extension.no_initialise) }",
    0,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/extension as sdk\npub fn go() { #(sdk.acp_plan, sdk.all_python_modules, sdk.chats, sdk.editor_sign_ins, sdk.named, sdk.plugin_kind, sdk.provider_model_choices, sdk.runs_sessions, sdk.stats, sdk.supports_platform, sdk.tiers, sdk.tool_names, sdk.unique_python_modules) }",
    0,
  )
  // Peers registration and lookup remain open to extensions.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/peers\npub fn go(p, k, v) { #(peers.register(p, k, v), peers.lookup(p, k), peers.lookup_status(p, k)) }",
    0,
  )
  // A local sharing an import's qualifier does not hide the module: Gleam
  // falls back to the module when the local's type lacks the field, and the
  // lint cannot see types, so every such access counts.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/settings_store as store\npub fn f(store: Int) { #(store, store.load) }",
    1,
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/settings_store as store\npub fn f(_store) { store.read }",
    [
      #("albedo_sdk/settings_store.read is reserved for the host", "store.read"),
    ],
  )
  // glinter's expression visitors skip assert messages, let assert messages,
  // and constant values, so the rule walks every expression itself.
  let peers_start = #(
    "albedo_sdk/peers.start is reserved for the host",
    "peers.start",
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/peers\nimport gleam/string\npub fn f(ok) { assert ok as string.inspect(peers.start([\"honcho\"])) }",
    [peers_start],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/peers\nimport gleam/string\npub fn f(r) { let assert Ok(_) = r as string.inspect(peers.start([\"honcho\"])) }",
    [peers_start],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/peers\npub const start = peers.start",
    [peers_start],
  )
  // An identical test/ file must not cause an exempt core module to fail.
  check_with(
    root,
    extension_raw_store.rule,
    [
      #(
        "extensions/alpha/test/twin_test.gleam",
        "import albedo_sdk/store\npub fn go(s) { s }",
      ),
    ],
    "apps/albedo/src/albedo/core_twin.gleam",
    "import albedo_sdk/store\npub fn go(s) { s }",
    0,
  )
  // Only the host binds a handle to a session: rebinding one would let it
  // read another session's history as its own.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.bind(s, \"other\") }",
    1,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.ledger(s) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.new(s, \"beta\", [\"beta_things\"]) }",
    1,
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage as scoped\npub fn go(s) { scoped.new(s, \"beta\", []) }",
    [#("storage.new builds a storage handle outside the host", "scoped.new")],
  )
  check_errors(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{new}\npub fn go(s) { new(s, \"beta\", []) }",
    [
      #(
        "storage.new builds a storage handle outside the host",
        "import albedo_sdk/storage.{new}",
      ),
    ],
  )
  // Only the host grants a handle a feature owner, and only a shared
  // library declares the owner of its tables.
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage\npub fn go(s, o) { storage.grant(s, [o]) }",
    1,
  )
  check(
    root,
    extension_raw_store.rule,
    "alpha/raw.gleam",
    "import albedo_sdk/storage.{owned_by}\npub fn owner() { owned_by(\"rolling\", []) }",
    1,
  )
  let owner =
    "import albedo_sdk/storage\npub const tables = [\"rolling_compaction_state\"]\npub fn owner() { storage.owned_by(\"rolling\", tables) }"
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    owner,
    0,
  )
  check(root, extension_raw_store.rule, "rolling/strategy.gleam", owner, 1)
  check_at(
    root,
    extension_raw_store.rule,
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "import albedo_sdk/storage\npub fn go(s) { storage.grant(s, []) }",
    1,
  )
  check_at(
    root,
    extension_raw_store.rule,
    "src/albedo_sdk/history.gleam",
    "import albedo_sdk/store\nimport albedo_sdk/storage\npub fn go(s) { storage.new(s, \"\", []) }",
    0,
  )
  // There is no baseline: every extension module is checked, nested ones
  // included, for a raw store import and for each core table its SQL
  // names.
  check(
    root,
    extension_raw_store.rule,
    "alpha/migrations/revision.gleam",
    "import albedo_sdk/store\npub fn go(ledger, run) { store.query(ledger, run) }",
    1,
  )
  check_errors(
    root,
    table_ownership.rule,
    "alpha/ingest.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT 1 FROM mail WHERE id=?1 UNION ALL SELECT 1 FROM transfer_occurrences WHERE key=?1\", [], d) }",
    [
      #(
        "mail is not a table the alpha extension declares",
        "\"SELECT 1 FROM mail WHERE id=?1 UNION ALL SELECT 1 FROM transfer_occurrences WHERE key=?1\"",
      ),
      #(
        "transfer_occurrences is not a table the alpha extension declares",
        "\"SELECT 1 FROM mail WHERE id=?1 UNION ALL SELECT 1 FROM transfer_occurrences WHERE key=?1\"",
      ),
    ],
  )

  // Identical files are each checked as their own extension's module, and
  // a finding they share is reported once.
  let shared =
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM alpha_items\", [], d) }"
  check_with(
    root,
    table_ownership.rule,
    [#("src/albedo_ext_gamma/copy.gleam", shared)],
    "src/albedo_ext_alpha/copy.gleam",
    shared,
    1,
  )
  let ghost =
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM \\\"ghost\\\"\", [], d) }"
  check_with(
    root,
    table_ownership.rule,
    [#("src/albedo_ext_alpha/twin.gleam", ghost)],
    "src/albedo_ext_alpha/copy.gleam",
    ghost,
    1,
  )
  // Another extension's created table, however it is quoted, and not when
  // only a string literal mentions it.
  let schema = #(
    "src/albedo_ext_alpha/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS alpha_items(id)\"",
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT * FROM sessions, [alpha_items]\", [], d) }",
    1,
  )
  check_with(
    root,
    table_ownership.rule,
    [schema],
    "src/albedo/session/reads.gleam",
    "pub fn read(db) { sqlite.rows(db, \"SELECT 'from alpha_items' FROM sessions -- join alpha_items\", [], d) }",
    0,
  )
  // A quoted, comma-listed, or commented table is still checked.
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"/* x */ SELECT * FROM alpha_items, `beta_things`\", [], d) }",
    1,
  )
  check(
    root,
    table_ownership.rule,
    "alpha/ledger.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT 'from ghost' FROM alpha_items\", [], d) }",
    0,
  )

  // A shared library's tables belong to the extension directory
  // `layout.library_tables` names for it: that directory's SQL and the
  // library's own may name them, any other extension's may not, and a
  // library may name no other table.
  let library = #(
    "packages/albedo_rolling/src/albedo_rolling.gleam",
    "pub const tables = [\"rolling_compaction_state\"]\npub fn initialise(db) { storage.exec(db, \"CREATE TABLE IF NOT EXISTS rolling_compaction_state(id); SELECT * FROM rolling_compaction_state\") }",
  )
  check_at(root, table_ownership.rule, library.0, library.1, 0)
  check_at(
    root,
    table_ownership.rule,
    library.0,
    library.1
      <> "\npub fn read(db) { storage.rows(db, \"SELECT * FROM sessions\", [], d) }",
    1,
  )
  let clean =
    "import albedo_sdk/storage\npub fn clean(db, s) { storage.run(db, \"DELETE FROM rolling_compaction_state\", []) }"
  check_with(
    root,
    table_ownership.rule,
    [library],
    "src/albedo_ext_rolling/extension.gleam",
    clean,
    0,
  )
  check_with_errors(
    root,
    table_ownership.rule,
    [library],
    "src/albedo_ext_snapcompact/extension.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM rolling_compaction_state\", [], d) }",
    [
      #(
        "rolling_compaction_state belongs to the rolling extension",
        "\"SELECT * FROM rolling_compaction_state\"",
      ),
      #(
        "rolling_compaction_state is not a table the snapcompact extension declares",
        "\"SELECT * FROM rolling_compaction_state\"",
      ),
    ],
  )
  // A library that owns no tables names none, and creates no core table.
  check_at(
    root,
    table_ownership.rule,
    "packages/albedo_models_dev/src/albedo_models_dev.gleam",
    "pub fn read(db) { storage.rows(db, \"SELECT * FROM models\", [], d) }",
    1,
  )
}

/// A module of `extension` whose schema creates `table`.
fn schema_of(extension: String, table: String) -> #(String, String) {
  #(
    "src/albedo_ext_" <> extension <> "/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS " <> table <> "(id)\"",
  )
}

/// Check a source after writing other files beside it, then remove them.
fn check_with(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  others: List(#(String, String)),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  list.each(others, fn(other) { write(root, other.0, other.1) })
  check_at(root, make_rule, path, source, count)
  list.each(others, fn(other) {
    let assert Ok(_) = simplifile.delete(root <> "/" <> other.0)
  })
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  Nil
}

fn check_with_errors(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  others: List(#(String, String)),
  path: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  list.each(others, fn(other) { write(root, other.0, other.1) })
  check_at_errors(root, make_rule, path, source, expected)
  list.each(others, fn(other) {
    let assert Ok(_) = simplifile.delete(root <> "/" <> other.0)
  })
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  Nil
}

fn check_errors(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  relative: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  check_at_errors(
    root,
    make_rule,
    "src/albedo_ext_" <> relative,
    source,
    expected,
  )
}

fn check_at_errors(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let actual =
    errors
    |> list.sort(fn(a, b) {
      let sa = rule.error_location(a)
      let sb = rule.error_location(b)
      order.break_tie(
        int.compare(sa.start, sb.start),
        int.compare(sa.end, sb.end),
      )
    })
    |> list.map(fn(err) {
      #(rule.error_message(err), slice_span(source, rule.error_location(err)))
    })
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> string.inspect(expected)
        <> ", found "
        <> string.inspect(actual),
      )
      panic as "unexpected findings"
    }
  }
}

fn slice_span(source: String, span: glance.Span) -> String {
  let bytes = bit_array.from_string(source)
  case bit_array.slice(bytes, span.start, span.end - span.start) {
    Ok(sliced) ->
      case bit_array.to_string(sliced) {
        Ok(text) -> text
        Error(_) -> ""
      }
    Error(_) -> ""
  }
}

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  relative: String,
  source: String,
  count: Int,
) -> Nil {
  check_at(root, make_rule, "src/albedo_ext_" <> relative, source, count)
}

/// Check a source written at a path relative to the fixture root.
fn check_at(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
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
