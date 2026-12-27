//// Which sessions watch which resources of which servers. A session
//// subscribes to a server's resource by URI; the manager keeps one listener
//// per server for the URIs its sessions watch, and an update is posted only
//// to the sessions whose subscription it falls under while they still hold
//// it, so an unsubscribe wins over every later update.

import albedo_clock
import albedo_env/log
import albedo_ext_mcp/channels/channels_ledger.{type Deliverable, type Status}
import albedo_ext_mcp/generated/sql/resources_sql
import albedo_ext_mcp/protocol/resources_wire
import albedo_ext_mcp/servers/origin.{type Origin, type Source}
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/storage
import albedo_sqlite
import albedo_sqlite/identifier
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub const tables = [
  "mcp_resource_subscriptions", "mcp_editor_resource_subscriptions",
]

/// Resources one session may watch.
pub const per_session = 64

/// Subscriptions the daemon holds across every session. The reads that gather
/// them all (`watches`, and what `post` reaches) carry this many rows, and a
/// trigger refuses any insert past it, a session moved in included.
pub const overall = 4096

pub type Subscription {
  Subscription(
    session: String,
    /// Which definitions `server` is read from.
    source: Source,
    server: String,
    uri: String,
    status: Status,
    /// Why the resource is not watched, when the listener said.
    detail: Option(String),
    created_at: Int,
  )
}

/// One stored subscription: the session, its server, and the URI.
pub type Watch {
  Watch(session: String, server: Origin, uri: String)
}

pub fn initialise(scope: storage.Storage) -> Result(Nil, String) {
  storage.writing(scope, resources_sql.initialise_schema(db: _))
}

fn subscription(row: resources_sql.ResourceRow) -> Subscription {
  Subscription(
    row.session,
    origin.parse(row.source),
    row.server,
    row.uri,
    channels_ledger.status(row.status),
    row.detail,
    row.created_at,
  )
}

/// Stores `session`'s subscription to `uri` on `server` from `source`, or
/// answers the one it has. Subscriptions of both sources count toward
/// `per_session`. A URI another session already watches on the same
/// configured server starts with that one's status, since the listener
/// reports only what changes.
pub fn subscribe(
  scope: storage.Storage,
  session: String,
  source: Source,
  server: String,
  uri: String,
) -> Result(Subscription, String) {
  use <- bool.guard(
    !resources_wire.valid(uri),
    Error("a resource URI is one line of at most 2048 bytes, and not empty"),
  )
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  use held <- result.try(
    list.try_map([origin.Configured, origin.Editor], fn(source) {
      resources_sql.list(
        db: connection,
        session: session,
        source: origin.name(source),
      )
    })
    |> result.map(list.flatten),
  )
  let name = origin.name(source)
  case
    list.find(held, fn(row) {
      row.source == name && row.server == server && row.uri == uri
    })
  {
    Ok(row) -> Ok(subscription(row))
    Error(Nil) -> {
      use <- bool.guard(
        list.length(held) >= per_session,
        Error("this session already watches as many resources as it may"),
      )
      use table <- result.try(table(source))
      use _ <- result.try(
        resources_sql.insert(
          db: connection,
          table: table,
          session: session,
          source: name,
          server: server,
          uri: uri,
          created_at: albedo_clock.system_ms(),
          overall: overall,
        )
        |> albedo_sqlite.first(
          missing: "the daemon already holds as many resource subscriptions as it may",
        ),
      )
      resources_sql.held(
        db: connection,
        session: session,
        source: name,
        server: server,
        uri: uri,
      )
      |> albedo_sqlite.first(
        missing: "the resource subscription was not stored",
      )
      |> result.map(subscription)
    }
  }
}

/// Removes `session`'s subscription to `uri` on `server` from `source`.
/// False when it had none.
pub fn unsubscribe(
  scope: storage.Storage,
  session: String,
  source: Source,
  server: String,
  uri: String,
) -> Result(Bool, String) {
  use table <- result.try(table(source))
  use connection <- storage.writing(scope)
  resources_sql.unsubscribe(
    db: connection,
    table: table,
    session: session,
    server: server,
    uri: uri,
  )
  |> result.map(fn(removed) { removed != [] })
}

/// `session`'s subscriptions to servers from `source`.
pub fn list(
  scope: storage.Storage,
  session: String,
  source: Source,
) -> Result(List(Subscription), String) {
  use connection <- storage.reading(scope)
  resources_sql.list(
    db: connection,
    session: session,
    source: origin.name(source),
  )
  |> result.map(list.map(_, subscription))
}

/// Every stored subscription.
pub fn watches(scope: storage.Storage) -> Result(List(Watch), String) {
  use connection <- storage.reading(scope)
  resources_sql.rows(db: connection)
  |> result.map(
    list.map(_, fn(row) {
      let server = origin.of(origin.parse(row.source), row.session, row.server)
      Watch(row.session, server, row.uri)
    }),
  )
}

/// Removes every subscription of a session that ended.
pub fn end_session(
  scope: storage.Storage,
  session: String,
) -> Result(Nil, String) {
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  list.try_each([origin.Configured, origin.Editor], fn(source) {
    use table <- result.try(table(source))
    resources_sql.remove_session(db: connection, table: table, session: session)
  })
}

/// Records where `server`'s listener stands for each of `uris`, for
/// `subscriptions()` to show.
pub fn report(
  scope: storage.Storage,
  server: Origin,
  uris: List(String),
  status: Status,
  detail: Option(String),
) -> Result(Nil, String) {
  use table <- result.try(table(origin.source(server)))
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  list.try_each(uris, fn(uri) {
    resources_sql.report(
      db: connection,
      table: table,
      status: channels_ledger.status_name(status),
      detail: detail,
      server: server.server,
      uri: uri,
      session: watcher_of(server),
    )
  })
}

/// The table `source`'s subscriptions are kept in.
fn table(source: Source) -> Result(identifier.Identifier, String) {
  identifier.parse(case source {
    origin.Configured -> "mcp_resource_subscriptions"
    origin.Editor -> "mcp_editor_resource_subscriptions"
  })
}

/// The inbox key an update to `uri` replaces a waiting one under: a
/// configured server's as every build posts it, and an editor's under a
/// prefix of its own.
fn key(source: Source, server: String, uri: String) -> String {
  case source {
    origin.Configured -> "mcp-resource:" <> server <> ":" <> uri
    origin.Editor -> "mcp-editor-resource:" <> server <> ":" <> uri
  }
}

/// The one session an editor's server is watched for; a configured server
/// is watched for every session.
fn watcher_of(server: Origin) -> Option(String) {
  case server {
    origin.ConfiguredServer(_) -> None
    origin.EditorServer(session:, ..) -> Some(session)
  }
}

/// Wakes each session whose subscription on `server` the update to `uri`
/// falls under, once, and only while that session still takes MCP events.
/// A newer update to the same URI replaces one still waiting, so a burst
/// reads as one wake. Answers how many sessions were posted. A session whose
/// inbox is full misses the update, which is logged; a storage failure is
/// the error and posts nothing.
pub fn post(
  scope: storage.Storage,
  inbox: input.Inbox,
  deliverable: Deliverable,
  watched: Origin,
  uri: String,
) -> Result(Int, String) {
  let server = watched.server
  let source = origin.source(watched)
  let body = resources_wire.render(server, uri)
  use table <- result.try(table(source))
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  use watchers <- result.try(resources_sql.watchers(
    db: connection,
    table: table,
    server: server,
    session: watcher_of(watched),
  ))
  let sessions =
    watchers
    |> list.filter(fn(row) { resources_wire.covers(row.uri, uri) })
    |> list.map(fn(row) { row.session })
    |> list.unique
    |> list.filter(deliverable(connection, _, source))
  list.try_fold(sessions, 0, fn(posted, session) {
    let letter =
      input.Input(
        to: session,
        from: input.Outside("mcp:" <> server),
        kind: letter.Event,
        text: body,
        display: "MCP resource updated: " <> server <> " " <> uri,
        delivery: letter.AfterTurn,
        key: input.Latest(key(source, server, uri)),
      )
    case inbox.post_in(connection, letter) {
      Ok(_) -> Ok(posted + 1)
      // A full inbox costs only its own session the update.
      Error(input.Full) -> {
        log.warning(
          "MCP resource update from "
          <> server
          <> " was not posted to "
          <> session
          <> ": the session's inbox is full",
        )
        Ok(posted)
      }
      Error(input.Failed(reason)) -> Error(reason)
    }
  })
}
