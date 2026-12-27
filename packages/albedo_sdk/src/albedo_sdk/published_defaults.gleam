//// One extension's global default as the daemon last published it to SQLite,
//// and the inherited grants a change of that default retires.
////
//// Every function runs on the caller's connection and touches SQLite only, so
//// a writer transaction may call it. Nothing here reads `extensions.json` or
//// takes the settings lock; `albedo_sdk/extension/grants` publishes the
//// defaults under that lock. Only the daemon host and the SDK call these:
//// they take any extension's name and check no capability, so extensions use
//// `albedo_sdk/selection`.

import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/result
import sqlight

/// Whether `name` is enabled by default, as last published.
pub fn default_in(
  conn: sqlight.Connection,
  name: String,
) -> Result(Bool, String) {
  extension_sql.default_enabled(db: conn, name:)
  |> albedo_sqlite.first("Missing extension default state")
  |> result.map(fn(enabled) { enabled == 1 })
}

/// Whether a grant of `name` last observed a default other than `enabled`.
pub fn default_changed(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Bool, String) {
  extension_sql.default_changed(
    db: db,
    name: name,
    enabled: enabled_int(enabled),
  )
  |> albedo_sqlite.first("Missing extension default state")
  |> result.map(fn(changed) { changed != 0 })
}

/// Records `enabled` as the default the grants of `name` observe, retiring
/// the inherited grants a disabled default ends. It writes only for a change.
pub fn observe(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Nil, String) {
  use changed <- result.try(default_changed(db, name, enabled))
  case changed {
    False -> Ok(Nil)
    True -> store.transaction(db, fn() { set_default(db, name, enabled) })
  }
}

fn set_default(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Nil, String) {
  extension_sql.reconcile_default(
    db: db,
    name: name,
    enabled: enabled_int(enabled),
  )
}

/// A default as the grant queries in `extension_sql` take it.
pub fn enabled_int(enabled: Bool) -> Int {
  use <- bool.guard(when: enabled, return: 1)
  0
}
