//// The `selection` capability: the daemon's saved extension selection as
//// an extension may read and change it. The host builds it from the core
//// selection (`albedo/assembly/composition/selection`), which owns
//// `extensions.json` and each session's choices; an extension never reads
//// those itself.

import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/published_defaults
import albedo_sdk/session_info
import albedo_sdk/sessions
import albedo_sdk/storage
import albedo_sqlite
import gleam/option.{type Option, Some}
import gleam/result
import sqlight

pub type Selection {
  Selection(
    /// Whether the named extension runs for sessions that make no choice of
    /// their own: the built-in defaults with the user's global choices
    /// applied, which is what mounts an extension's service. An unreadable
    /// `extensions.json` keeps the built-in defaults.
    enabled_by_default: fn(String) -> Bool,
    /// Whether a session permits a globally enabled extension. A failed read denies delivery.
    session_allows: fn(storage.Storage, String, String) -> Bool,
    /// The models whose context cap the user raised for every session.
    raised_caps: fn() -> List(String),
    /// Raises (`True`) or restores (`False`) a model's context cap for every
    /// session.
    raise_cap: fn(String, Bool) -> Result(Nil, String),
  )
}

/// The identity of this extension's current explicit session opt-in. A
/// disable or return to inheritance revokes it atomically with the choice.
pub fn grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "grant_in", session))
  extension_sql.grant(conn, session, storage.extension(db))
  |> albedo_sqlite.optional_first
}

/// Start using the current explicit opt-in. A global default by itself
/// never grants permission to export a conversation.
pub fn acquire_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "acquire_grant_in", session))
  use _ <- result.try(extension_sql.acquire_grant(
    conn,
    session,
    storage.extension(db),
  ))
  grant_in(db, conn, session)
}

/// Run on the writer with this extension's global default, read there from
/// SQLite (`published_defaults.default_in`). If a default change turned the
/// extension off, retire inherited grants before running the caller's
/// operation. A refused network send or a transaction the caller rolls back
/// cannot revive them.
pub fn with_effective_default(
  db: storage.Storage,
  run: fn(sqlight.Connection, Bool) -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(storage.permit(
    db,
    "albedo_sdk/selection",
    "with_effective_default",
  ))
  use conn <- storage.writing(db)
  let enabled =
    published_defaults.default_in(conn, storage.extension(db))
    |> result.unwrap(False)
  use _ <- result.try(published_defaults.observe(
    conn,
    storage.extension(db),
    enabled,
  ))
  run(conn, enabled)
}

/// Read the token for the current selection. The caller supplies the
/// daemon's resolved default on a writer and a session override takes precedence.
pub fn effective_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "effective_grant_in", session))
  use _ <- result.try(published_defaults.observe(
    conn,
    storage.extension(db),
    enabled_by_default,
  ))
  current_token(db, conn, session, enabled_by_default)
}

fn current_token(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  extension_sql.effective_grant(
    db: conn,
    name: storage.extension(db),
    session:,
    enabled: published_defaults.enabled_int(enabled_by_default),
  )
  |> albedo_sqlite.optional_first
}

/// Acquire a token for this extension while its effective selection is on.
/// This preserves delivery state when an override and its default agree.
pub fn acquire_effective_grant_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  enabled_by_default: Bool,
) -> Result(Option(String), String) {
  use _ <- result.try(permit_grant(db, "acquire_effective_grant_in", session))
  use _ <- result.try(published_defaults.observe(
    conn,
    storage.extension(db),
    enabled_by_default,
  ))
  use _ <- result.try(extension_sql.acquire_effective_grant(
    db: conn,
    name: storage.extension(db),
    session:,
    enabled: published_defaults.enabled_int(enabled_by_default),
  ))
  current_token(db, conn, session, enabled_by_default)
}

/// Whether `session` permits this extension according to `session_extensions`.
pub fn session_allows_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
) -> Result(Bool, String) {
  use _ <- result.try(permit_grant(db, "session_allows_in", session))
  use allowed <- result.map(
    extension_sql.session_allows(
      db: conn,
      session:,
      name: storage.extension(db),
    )
    |> albedo_sqlite.first(missing: "session_allows unavailable"),
  )
  allowed == 1
}

/// Whether `name` runs for sessions that make no choice of their own, read on
/// the caller's connection from the defaults the daemon published to SQLite.
/// A writer callback reads the default here and never from `extensions.json`,
/// whose settings lock it must not wait for. A failed read answers `False`.
pub fn default_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  name: String,
) -> Bool {
  case storage.permit(db, "albedo_sdk/selection", "default_in") {
    Error(_) -> False
    Ok(Nil) -> published_default(conn, name)
  }
}

/// Whether `name` is enabled for `session`, resolving an explicit row in
/// `session_extensions` against the daemon's published global default.
pub fn session_enabled(
  db: storage.Storage,
  session: String,
  name: String,
) -> Bool {
  case storage.permit(db, "albedo_sdk/selection", "session_enabled") {
    Error(_) -> False
    Ok(Nil) ->
      storage.reading(db, fn(conn) {
        Ok(resolve_session_enabled(conn, session, name))
      })
      |> result.unwrap(False)
  }
}

/// `session_enabled` on the caller's connection. Inside a writer transaction
/// it answers in order with any default change or session choice.
pub fn session_enabled_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  name: String,
) -> Bool {
  case storage.permit(db, "albedo_sdk/selection", "session_enabled_in") {
    Error(_) -> False
    Ok(Nil) -> resolve_session_enabled(conn, session, name)
  }
}

/// Whether `name` is enabled for `session` and `session` stands active on
/// this daemon (`Standing(importing: False, moved: False)`).
pub fn deliverable(db: storage.Storage, session: String, name: String) -> Bool {
  case storage.permit(db, "albedo_sdk/selection", "deliverable") {
    Error(_) -> False
    Ok(Nil) ->
      storage.reading(db, fn(conn) {
        Ok(resolve_deliverable(db, conn, session, name))
      })
      |> result.unwrap(False)
  }
}

/// `deliverable` on the caller's connection. Check it inside the transaction
/// that delivers, so a default change, a session choice, or a move that
/// commits first refuses the delivery.
pub fn deliverable_in(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  name: String,
) -> Bool {
  case storage.permit(db, "albedo_sdk/selection", "deliverable_in") {
    Error(_) -> False
    Ok(Nil) -> resolve_deliverable(db, conn, session, name)
  }
}

fn published_default(conn: sqlight.Connection, name: String) -> Bool {
  published_defaults.default_in(conn, name) |> result.unwrap(False)
}

fn resolve_session_enabled(
  conn: sqlight.Connection,
  session: String,
  name: String,
) -> Bool {
  case extension_sql.session_override(db: conn, session:, name:) {
    Ok([1]) -> True
    Ok([0]) -> False
    Ok([]) -> published_default(conn, name)
    _ -> False
  }
}

fn resolve_deliverable(
  db: storage.Storage,
  conn: sqlight.Connection,
  session: String,
  name: String,
) -> Bool {
  case sessions.standing_in(db, conn, session) {
    Ok(Some(session_info.Standing(importing: False, moved: False))) ->
      resolve_session_enabled(conn, session, name)
    _ -> False
  }
}

fn permit_grant(
  db: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(storage.permit(db, "albedo_sdk/selection", function))
  storage.permit_session(db, "albedo_sdk/selection", function, session)
}
