//// The vent ledger: what the model found worth complaining about, kept for
//// the user to review. The model writes and lists; the user triages through
//// /paperclips. Rows live in the shared ledger store under one global table:
//// every session sees every vent, and each row records the session and
//// workspace that filed it, plus the reply the user answered it with and,
//// when a model closed it, the note on what fixed it and the session that did.

import albedo_ext_paperclips/generated/sql/ledger_sql
import albedo_sdk/sessions as session_facts
import albedo_sdk/storage
import albedo_sqlite
import albedo_wire/paperclips as wire
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Vent {
  Vent(
    id: Int,
    title: String,
    topic: wire.PaperclipTopic,
    message: String,
    suggestion: String,
    reply: String,
    status: wire.PaperclipStatus,
    session: Option(String),
    cwd: String,
    created_at: String,
    resolution: String,
    resolved_by: Option(String),
    revision: Int,
    updated_at: String,
  )
}

pub type Error {
  Invalid(String)
  NotFound
  Conflict
  Storage(String)
}

pub type Store =
  storage.Storage

/// The table the paperclips extension creates.
pub const tables = ["paperclips"]

fn vent_from_row(row: ledger_sql.VentRow) -> Result(Vent, String) {
  use topic <- result.try(
    wire.paperclip_topic_from_string(row.topic)
    |> result.replace_error("invalid stored topic"),
  )
  use status <- result.try(
    wire.paperclip_status_from_string(row.status)
    |> result.replace_error("invalid stored status"),
  )
  Ok(Vent(
    row.id,
    row.title,
    topic,
    row.message,
    row.suggestion,
    row.reply,
    status,
    row.session,
    row.cwd,
    row.created_at,
    row.resolution,
    row.resolved_by,
    row.revision,
    row.updated_at,
  ))
}

pub fn to_json(vent: Vent) -> json.Json {
  json.object([
    #("id", json.int(vent.id)),
    #("title", json.string(vent.title)),
    #("topic", wire.encode_paperclip_topic(vent.topic)),
    #("message", json.string(vent.message)),
    #("suggestion", json.string(vent.suggestion)),
    #("reply", json.string(vent.reply)),
    #("status", wire.encode_paperclip_status(vent.status)),
    #("session", json.nullable(vent.session, json.string)),
    #("cwd", json.string(vent.cwd)),
    #("created_at", json.string(vent.created_at)),
    #("resolution", json.string(vent.resolution)),
    #("resolved_by", json.nullable(vent.resolved_by, json.string)),
  ])
}

fn within(limit: Int) -> Result(Nil, Error) {
  use <- bool.guard(
    when: limit < 1 || limit > 200,
    return: Error(Invalid("1 <= limit <= 200 required")),
  )
  Ok(Nil)
}

fn has_nul(text: String) -> Bool {
  string.contains(text, "\u{0000}")
}

fn validate(
  title: String,
  message: String,
  suggestion: String,
) -> Result(Nil, Error) {
  use <- bool.guard(
    when: list.any([title, message, suggestion], has_nul),
    return: Error(Invalid("vent text cannot contain NUL bytes")),
  )
  use <- bool.guard(
    when: string.trim(message) == "",
    return: Error(Invalid("a vent needs a message")),
  )
  use <- bool.guard(
    when: string.code_unit_size(title) > 4096
      || string.code_unit_size(suggestion) > 16_384
      || string.code_unit_size(message) > 32_768,
    return: Error(Invalid("vent text is too long")),
  )
  Ok(Nil)
}

/// Files one vent. `cwd` and `session` record where it came from; the
/// ledger itself is global.
pub fn create(
  store: Store,
  cwd: String,
  topic: wire.PaperclipTopic,
  title: String,
  message: String,
  suggestion: String,
  session: Option(String),
) -> Result(Vent, Error) {
  use _ <- result.try(validate(title, message, suggestion))
  storage.query(store, ledger_sql.create(
    db: _,
    cwd: cwd,
    title: string.trim(title),
    topic: wire.paperclip_topic_to_string(topic),
    message: message,
    suggestion: suggestion,
    session: session,
  ))
  |> result.try(list.try_map(_, vent_from_row))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

/// The most recent vents anywhere, newest first, so review starts at the top.
pub fn list(store: Store, limit: Int) -> Result(List(Vent), Error) {
  page(store, 0, limit)
}

/// The display name for each of `ids`, one query for a whole listing: the
/// name someone gave the session, else a child's family name, else its
/// title — the same precedence the agents view uses. An unnamed session, or
/// one whose row is already gone, is left out; the caller falls back to the
/// id.
pub fn session_labels(
  store: Store,
  ids: List(String),
) -> Result(Dict(String, String), Error) {
  session_facts.names(store, ids)
  |> result.map_error(Storage)
  |> result.map(fn(found) {
    list.filter_map(found, fn(names) {
      case label(names) {
        "" -> Error(Nil)
        shown -> Ok(#(names.id, shown))
      }
    })
    |> dict.from_list
  })
}

fn label(names: session_facts.Names) -> String {
  case names.given, names.family, names.title {
    "", Some(family), _ -> family
    "", None, "new session" -> ""
    "", None, title -> title
    given, _, _ -> given
  }
}

pub fn get(store: Store, id: Int) -> Result(Vent, Error) {
  storage.snapshot(store, get_on(_, id))
}

fn get_on(db: sqlight.Connection, id: Int) -> Result(Vent, Error) {
  ledger_sql.get(db: db, id: id)
  |> result.try(list.try_map(_, vent_from_row))
  |> result.map_error(Storage)
  |> albedo_sqlite.first(missing: NotFound)
}

/// Closes a vent a model fixed, recording what fixed it and which session
/// said so. Only a vent still awaiting triage can be resolved this way; the
/// user's own decisions stand.
pub fn resolve(
  store: Store,
  id: Int,
  note: String,
  session: String,
) -> Result(Vent, Error) {
  use _ <- result.try(
    case string.trim(note), string.code_unit_size(note) > 16_384 {
      "", _ ->
        Error(Invalid("say what fixed the vent: paperclips.resolve(id, note)"))
      _, True -> Error(Invalid("vent text is too long"))
      _, False -> Ok(Nil)
    },
  )
  storage.query(store, fn(db) {
    use vent <- result.try(get_on(db, id))
    use _ <- result.try(case vent.status {
      wire.PaperclipStatusOpen | wire.PaperclipStatusAcknowledged -> Ok(Nil)
      status ->
        Error(Invalid(
          "vent #"
          <> int.to_string(id)
          <> " is already "
          <> wire.paperclip_status_to_string(status),
        ))
    })
    ledger_sql.resolve(
      db: db,
      resolution: string.trim(note),
      session: Some(session),
      id: id,
    )
    |> result.try(list.try_map(_, vent_from_row))
    |> result.map_error(Storage)
    |> albedo_sqlite.first(missing: NotFound)
  })
}

/// A bounded stable collection page, newest first.
pub fn page(
  store: Store,
  before: Int,
  limit: Int,
) -> Result(List(Vent), Error) {
  use _ <- result.try(within(limit))
  let read = case before {
    0 -> ledger_sql.list(db: _, limit:)
    _ -> ledger_sql.page(db: _, before:, limit:)
  }
  storage.reading(store, read)
  |> result.try(list.try_map(_, vent_from_row))
  |> result.map_error(Storage)
}

/// Compare and change in the durable owner's single serialized call.
pub fn patch(store: Store, candidate: Vent) -> Result(Vent, Error) {
  use _ <- result.try(
    case
      string.code_unit_size(candidate.reply) <= 16_384
      && string.code_unit_size(candidate.resolution) <= 16_384
    {
      True -> Ok(Nil)
      False -> Error(Invalid("paperclip text exceeds its byte limit"))
    },
  )
  storage.query(store, fn(db) {
    use current <- result.try(get_on(db, candidate.id))
    case current.revision == candidate.revision {
      False -> Error(Conflict)
      True ->
        ledger_sql.update_at_revision(
          db: db,
          status: wire.paperclip_status_to_string(candidate.status),
          reply: candidate.reply,
          resolution: candidate.resolution,
          id: candidate.id,
          revision: candidate.revision,
        )
        |> result.try(list.try_map(_, vent_from_row))
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
    }
  })
}

pub fn delete_observed(
  store: Store,
  id: Int,
  revision: Int,
) -> Result(Vent, Error) {
  storage.query(store, fn(db) {
    use current <- result.try(get_on(db, id))
    case current.revision == revision {
      False -> Error(Conflict)
      True ->
        ledger_sql.delete_at_revision(db: db, id: id, revision: revision)
        |> result.try(list.try_map(_, vent_from_row))
        |> result.map_error(Storage)
        |> albedo_sqlite.first(missing: Conflict)
    }
  })
}
