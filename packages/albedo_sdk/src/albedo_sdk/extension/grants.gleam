//// The daemon's global extension defaults as writer transactions read them,
//// and this daemon's durable grants reconciled to them.
////
//// `extensions.json` holds the user's global choices, and the settings lock
//// guards it. A writer transaction must never take that lock, because core
//// configuration holds it while it waits for the writer. So the resolved
//// defaults are published to `extension_defaults` in SQLite, and every check
//// inside a writer transaction reads them there. A default change commits
//// in order with the deliveries it gates: a delivery that commits after the
//// change sees it.

import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/published_defaults
import albedo_sdk/settings_store
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/json
import gleam/list
import gleam/result
import sqlight

/// Reads the resolved defaults with `defaults` under `home`'s settings lock,
/// then publishes them on the writer while still holding it. Every publisher
/// holds the lock from its read to its commit, so a later settings change
/// always publishes after an earlier one and no stale read overwrites it.
/// Taking the writer while holding the settings lock is the order core
/// configuration uses too.
/// Answers the defaults it published.
pub fn publish(
  ledger: store.Store,
  home: String,
  defaults: fn() -> List(String),
) -> Result(List(String), String) {
  settings_store.with_lock(home, fn() {
    let enabled = defaults()
    use _ <- result.map(
      store.writing(ledger, fn(conn) {
        store.transaction(conn, fn() { publish_in(conn, enabled) })
      }),
    )
    enabled
  })
}

/// Publishes `enabled`, the extensions enabled by default, in the caller's
/// transaction and retires the inherited grants a disabled default ends.
/// The caller holds the settings lock it read `enabled` under.
pub fn publish_in(
  conn: sqlight.Connection,
  enabled: List(String),
) -> Result(Nil, String) {
  let names = json.to_string(json.array(enabled, json.string))
  use _ <- result.try(extension_sql.drop_defaults(db: conn, names:))
  use _ <- result.try(extension_sql.add_defaults(db: conn, names:))
  reconcile(conn, list.contains(enabled, _))
}

/// The last published value, read without taking the settings lock.
pub fn default_in(
  conn: sqlight.Connection,
  name: String,
) -> Result(Bool, String) {
  published_defaults.default_in(conn, name)
}

/// Reconcile inherited grants on the caller's connection.
pub fn observe(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Nil, String) {
  published_defaults.observe(db, name, enabled)
}

fn reconcile(
  db: sqlight.Connection,
  enabled: fn(String) -> Bool,
) -> Result(Nil, String) {
  use names <- result.try(extension_sql.effective_grant_names(db))
  list.try_each(names, fn(name) { observe(db, name, enabled(name)) })
}

/// Whether the published defaults or the grants differ from `enabled`, read
/// on a reader so session preparation contacts the writer only for a change.
pub fn needs_reconciliation(
  db: sqlight.Connection,
  enabled: List(String),
) -> Result(Bool, String) {
  use differ <- result.try(
    extension_sql.defaults_differ(
      db:,
      names: json.to_string(json.array(enabled, json.string)),
    )
    |> albedo_sqlite.first("Missing extension default state"),
  )
  use <- bool_or(differ == 1)
  use names <- result.try(extension_sql.effective_grant_names(db))
  use changes <- result.map(
    list.try_map(names, fn(name) {
      published_defaults.default_changed(db, name, list.contains(enabled, name))
    }),
  )
  list.contains(changes, True)
}

fn bool_or(
  known: Bool,
  otherwise: fn() -> Result(Bool, String),
) -> Result(Bool, String) {
  use <- bool.guard(when: known, return: Ok(True))
  otherwise()
}
