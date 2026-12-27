//// An ACP editor's MCP subscriptions live in tables of their own beside the
//// configured servers' tables, which keep the schema every older build
//// gives them, so a build that knows no editor subscription opens a home
//// this one upgraded and reads it as that build left it.
////
//// Defects: a change to a configured table's schema or a migration on it, a
//// breaking mcp migration, or an editor table whose columns drift from its
//// configured table's.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_mcp
import albedo_ext_mcp/channels/channels_ledger
import albedo_ext_mcp/events/events_ledger
import albedo_ext_mcp/resources/resources_ledger
import albedo_sdk/extension
import albedo_sdk/migration
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option}
import sqlight

/// The extension's storage handle reaches only the tables it declares, so
/// it declares each kind's configured and editor tables.
pub fn the_extension_declares_every_subscription_table_test() -> Nil {
  let declared = albedo_ext_mcp.configured_extension().tables
  list.flatten([
    events_ledger.tables,
    channels_ledger.tables,
    resources_ledger.tables,
  ])
  |> list.each(fn(table) {
    assert list.contains(declared, table)
  })
}

/// What `sqlite_master` holds for the configured tables, as every build
/// before editor subscriptions creates them.
const configured_schema = [
  #(
    "table",
    "mcp_channel_subscriptions",
    "CREATE TABLE mcp_channel_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server)\n) WITHOUT ROWID",
  ),
  #(
    "index",
    "mcp_event_subscriptions_due",
    "CREATE INDEX mcp_event_subscriptions_due ON mcp_event_subscriptions(status,next_at)",
  ),
  #(
    "index",
    "mcp_event_subscriptions_session",
    "CREATE INDEX mcp_event_subscriptions_session ON mcp_event_subscriptions(session)",
  ),
  #(
    "table",
    "mcp_event_subscriptions",
    "CREATE TABLE mcp_event_subscriptions (\n id TEXT PRIMARY KEY,\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n fingerprint TEXT NOT NULL,\n name TEXT NOT NULL,\n arguments TEXT NOT NULL,\n cursor TEXT,\n max_age_ms INTEGER,\n next_at INTEGER NOT NULL,\n failures INTEGER NOT NULL DEFAULT 0 CHECK(failures >= 0),\n status TEXT NOT NULL DEFAULT 'active' CHECK(status IN ('active','paused')),\n detail TEXT,\n truncated INTEGER NOT NULL DEFAULT 0 CHECK(truncated IN (0,1)),\n seen TEXT NOT NULL DEFAULT '[]',\n seen_bytes INTEGER NOT NULL DEFAULT 2 CHECK(seen_bytes >= 0),\n created_at INTEGER NOT NULL,\n filtered INTEGER NOT NULL DEFAULT 0 CHECK(filtered IN (0,1)),\n filter TEXT,\n pending TEXT\n)",
  ),
  #(
    "trigger",
    "mcp_event_subscriptions_capacity",
    "CREATE TRIGGER mcp_event_subscriptions_capacity\nBEFORE INSERT ON mcp_event_subscriptions\nWHEN (SELECT count(*) FROM mcp_event_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_event_subscriptions WHERE session=NEW.session) >= 1024\nBEGIN\n SELECT RAISE(ABORT, 'MCP Events stored subscription capacity exceeded');\nEND",
  ),
  #(
    "index",
    "mcp_resource_subscriptions_server",
    "CREATE INDEX mcp_resource_subscriptions_server ON mcp_resource_subscriptions(server, uri)",
  ),
  #(
    "table",
    "mcp_resource_subscriptions",
    "CREATE TABLE mcp_resource_subscriptions (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n server TEXT NOT NULL,\n uri TEXT NOT NULL,\n status TEXT NOT NULL DEFAULT 'connecting' CHECK(status IN ('connecting','listening','unavailable')),\n detail TEXT,\n created_at INTEGER NOT NULL,\n PRIMARY KEY(session, server, uri)\n) WITHOUT ROWID",
  ),
  #(
    "trigger",
    "mcp_resource_subscriptions_capacity",
    "CREATE TRIGGER mcp_resource_subscriptions_capacity\nBEFORE INSERT ON mcp_resource_subscriptions\nWHEN (SELECT count(*) FROM mcp_resource_subscriptions) >= 4096\n  OR (SELECT count(*) FROM mcp_resource_subscriptions WHERE session=NEW.session) >= 64\nBEGIN\n SELECT RAISE(ABORT, 'MCP resource subscription capacity exceeded');\nEND",
  ),
]

const pairs = [
  #("mcp_event_subscriptions", "mcp_editor_event_subscriptions"),
  #("mcp_channel_subscriptions", "mcp_editor_channel_subscriptions"),
  #("mcp_resource_subscriptions", "mcp_editor_resource_subscriptions"),
]

/// Runs the extension's initialisers and every schema migration it
/// declares, as a startup does.
fn start_up(db: store.Store) -> Nil {
  let scope =
    storage.new(
      db,
      "mcp",
      list.flatten([
        events_ledger.tables,
        channels_ledger.tables,
        resources_ledger.tables,
      ]),
    )
  let assert Ok(_) = events_ledger.initialise(scope)
  let assert Ok(_) = channels_ledger.initialise(scope)
  let assert Ok(_) = resources_ledger.initialise(scope)
  list.each(migrations(), fn(found) {
    case found {
      extension.SchemaMigration(_, _, apply) -> {
        let assert Ok(Nil) = store.query(db, apply)
        Nil
      }
      extension.DataMigration(..) -> Nil
    }
  })
}

fn migrations() -> List(extension.Migration) {
  list.filter_map(albedo_ext_mcp.configured_extension().plugins, fn(plugin) {
    case plugin {
      extension.MigrationPlugin(found) -> Ok(found)
      _ -> Error(Nil)
    }
  })
}

/// The schema entries of the configured tables.
fn configured(db: store.Store) -> List(#(String, String, String)) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT type,name,sql FROM sqlite_master WHERE sql IS NOT NULL AND tbl_name IN ('mcp_event_subscriptions','mcp_channel_subscriptions','mcp_resource_subscriptions') ORDER BY tbl_name,type,name",
      [],
      {
        use kind <- decode.field(0, decode.string)
        use name <- decode.field(1, decode.string)
        use sql <- decode.field(2, decode.string)
        decode.success(#(kind, name, sql))
      },
    )
  rows
}

fn columns(
  db: store.Store,
  table: String,
) -> List(#(String, String, Int, Option(String), Int)) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT name,type,\"notnull\",dflt_value,pk FROM pragma_table_xinfo(?) ORDER BY cid",
      [sqlight.text(table)],
      {
        use name <- decode.field(0, decode.string)
        use kind <- decode.field(1, decode.string)
        use required <- decode.field(2, decode.int)
        use default <- decode.field(3, decode.optional(decode.string))
        use key <- decode.field(4, decode.int)
        decode.success(#(name, kind, required, default, key))
      },
    )
  rows
}

pub fn a_new_home_gets_the_configured_tables_older_builds_create_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  start_up(db)
  assert configured(db) == configured_schema
  assert store.close(db) == Ok(Nil)
}

/// A home an older build created keeps its configured tables and rows as
/// they were, beside the editor tables this build adds.
pub fn an_older_home_keeps_its_configured_tables_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let #(tables, others) =
    list.partition(configured_schema, fn(entry) { entry.0 == "table" })
  list.each(list.append(tables, others), fn(entry) {
    let assert Ok(Nil) = store_fixture.write(db, entry.2, [])
  })
  start_up(db)
  start_up(db)
  assert configured(db) == configured_schema
  list.each(pairs, fn(pair) {
    assert columns(db, pair.1) == columns(db, pair.0)
  })
  assert store.close(db) == Ok(Nil)
}

pub fn every_mcp_migration_is_additive_test() -> Nil {
  assert migrations() != []
  assert list.all(migrations(), fn(found) {
    found.compatibility == migration.Additive
  })
}
