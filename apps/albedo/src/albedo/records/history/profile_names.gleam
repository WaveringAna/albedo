//// Which provider profile a session runs on, and whose rows are whose after a
//// profile is renamed or deleted.

import albedo/generated/sql/records/history/conversation_sql
import albedo_sdk/store
import gleam/list
import gleam/option.{Some}
import gleam/result
import sqlight

pub fn assign_provider(
  store: store.Store,
  provider: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.assign_provider(
    db: _,
    provider: Some(provider),
  ))
}

/// A session's note that its rows up to `through` tagged `from` were written
/// by the profile now named `to`, or by a profile that is gone when `to` is
/// `retired`.
pub type ProfileRename {
  ProfileRename(from: String, to: String, through: Int)
}

/// Moves every session on a renamed profile to its new name. Rewriting the
/// provider tag of each row would rewrite every payload, so each session with
/// rows from it (`session_profiles`, whether it still runs on it or not) notes
/// the rename instead, and its rows are read under the new name. The
/// configuration revision moves too, so a client holding the old name reads
/// again.
///
/// Rows belong to the profile that wrote them, not to its name. A rename never
/// takes a name a profile holds, so rows already tagged `to` were written by a
/// profile that is gone, and they are retired first: the renamed profile does
/// not take them over.
pub fn rename_provider(
  store: store.Store,
  from: String,
  to: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(retire_in(db, to))
      // Notes already naming `from` now name `to`, so one note is one step.
      use _ <- result.try(conversation_sql.redirect_profile_renames(
        db: db,
        to_name: to,
        to_name_2: from,
      ))
      use _ <- result.try(conversation_sql.record_profile_rename(
        db: db,
        from_name: from,
        to_name: to,
        provider: from,
      ))
      conversation_sql.rename_session_provider(
        db: db,
        provider: Some(to),
        provider_2: from,
      )
    })
  })
}

/// Retires a deleted profile's rows: they belong to no profile now, and a
/// profile that later takes the name does not take them over.
pub fn retire_provider(
  store: store.Store,
  name: String,
) -> Result(Nil, String) {
  store.query(store, fn(db) {
    store.transaction(db, fn() { retire_in(db, name) })
  })
}

/// Notes that rows tagged `name`, and rows a rename gave to `name`, belong to
/// no profile (`retired`).
fn retire_in(db: sqlight.Connection, name: String) -> Result(Nil, String) {
  use _ <- result.try(conversation_sql.redirect_profile_renames(
    db: db,
    to_name: retired,
    to_name_2: name,
  ))
  conversation_sql.record_profile_rename(
    db: db,
    from_name: name,
    to_name: retired,
    provider: name,
  )
}

/// The profile name of a row whose profile is gone. No profile has an empty
/// name, so such a row never replays to one.
pub const retired = ""

/// The renames a session noted, oldest first.
pub fn profile_renames(
  store: store.Store,
  session: String,
) -> Result(List(ProfileRename), String) {
  store.reading(store, fn(connection) {
    conversation_sql.profile_renames(db: connection, session: session)
    |> result.map(
      list.map(_, fn(row) {
        let from = row.from_name
        let to = row.to_name
        let through = row.through_seq
        ProfileRename(from, to, through)
      }),
    )
  })
}

/// The profile a row tagged `provider` at `seq` belongs to now: the earliest
/// note that covers it, since a later one renamed a profile that reused the
/// name. `retired` when that profile is gone.
pub fn renamed(
  renames: List(ProfileRename),
  provider: String,
  seq: Int,
) -> String {
  list.find(renames, fn(rename) {
    rename.from == provider && seq <= rename.through
  })
  |> result.map(fn(rename) { rename.to })
  |> result.unwrap(provider)
}

pub fn assign_session_provider(
  store: store.Store,
  id: String,
  provider: String,
) -> Result(Nil, String) {
  store.writing(store, conversation_sql.assign_session_provider(
    db: _,
    provider: Some(provider),
    id: id,
  ))
}
