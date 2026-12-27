//// Which sessions listen to which channel servers. A session subscribes to a
//// server by name; the manager keeps one listener per stored pair, and an
//// event is posted only while its pair is still stored, so an unsubscribe
//// wins over every later push from its old listener.

import albedo_bytes/ids
import albedo_clock
import albedo_ext_mcp/generated/sql/channels_sql
import albedo_ext_mcp/servers/origin.{type Origin, type Source}
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/storage
import albedo_sqlite
import albedo_sqlite/identifier
import gleam/bool
import gleam/list
import gleam/option.{type Option}
import gleam/result
import sqlight

pub const tables = [
  "mcp_channel_subscriptions", "mcp_editor_channel_subscriptions",
]

/// Channel servers one session may listen to.
pub const per_session = 16

/// Where a pair's listener stands, as its worker last reported it.
pub type Status {
  /// The listener has not opened the server yet, or is trying again.
  Connecting
  /// The server is open and its events are delivered.
  Listening
  /// The server cannot be listened to as it is configured.
  Unavailable
}

pub type Subscription {
  Subscription(
    session: String,
    /// Which definitions `server` is read from.
    source: Source,
    server: String,
    status: Status,
    /// Why the listener is not listening, when it said.
    detail: Option(String),
    created_at: Int,
  )
}

/// Whether a session still takes MCP events from servers of a source, read
/// on the posting transaction's connection (`events_ledger.Deliverable`).
pub type Deliverable =
  fn(sqlight.Connection, String, Source) -> Bool

pub fn initialise(scope: storage.Storage) -> Result(Nil, String) {
  storage.writing(scope, channels_sql.initialise_schema(db: _))
}

fn subscription(row: channels_sql.ChannelRow) -> Subscription {
  Subscription(
    row.session,
    origin.parse(row.source),
    row.server,
    status(row.status),
    row.detail,
    row.created_at,
  )
}

/// The status a stored name stands for.
pub fn status(name: String) -> Status {
  case name {
    "listening" -> Listening
    "unavailable" -> Unavailable
    _ -> Connecting
  }
}

pub fn status_name(status: Status) -> String {
  case status {
    Connecting -> "connecting"
    Listening -> "listening"
    Unavailable -> "unavailable"
  }
}

/// Stores `session`'s subscription to `server` from `source`, or answers the
/// one it has. Subscriptions of both sources count toward `per_session`.
pub fn subscribe(
  scope: storage.Storage,
  session: String,
  source: Source,
  server: String,
) -> Result(Subscription, String) {
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  use held <- result.try(
    list.try_map([origin.Configured, origin.Editor], fn(source) {
      channels_sql.list(
        db: connection,
        session: session,
        source: origin.name(source),
      )
    })
    |> result.map(list.flatten),
  )
  let name = origin.name(source)
  case list.find(held, fn(row) { row.source == name && row.server == server }) {
    Ok(row) -> Ok(subscription(row))
    Error(Nil) -> {
      use <- bool.guard(
        list.length(held) >= per_session,
        Error("this session already listens to as many channels as it may"),
      )
      use table <- result.try(table(source))
      use _ <- result.try(
        channels_sql.insert(
          db: connection,
          table: table,
          session: session,
          server: server,
          created_at: albedo_clock.system_ms(),
        )
        |> albedo_sqlite.first(
          missing: "the channel subscription was not stored",
        ),
      )
      channels_sql.held(
        db: connection,
        session: session,
        source: name,
        server: server,
      )
      |> albedo_sqlite.first(missing: "the channel subscription was not stored")
      |> result.map(subscription)
    }
  }
}

/// Removes `session`'s subscription to `server` from `source`. False when it
/// had none.
pub fn unsubscribe(
  scope: storage.Storage,
  session: String,
  source: Source,
  server: String,
) -> Result(Bool, String) {
  use table <- result.try(table(source))
  use connection <- storage.writing(scope)
  channels_sql.unsubscribe(
    db: connection,
    table: table,
    session: session,
    server: server,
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
  channels_sql.list(
    db: connection,
    session: session,
    source: origin.name(source),
  )
  |> result.map(list.map(_, subscription))
}

/// Every stored subscription, as its session and its server.
pub fn pairs(
  scope: storage.Storage,
) -> Result(List(#(String, Origin)), String) {
  use connection <- storage.reading(scope)
  channels_sql.pairs(db: connection)
  |> result.map(
    list.map(_, fn(row) {
      #(
        row.session,
        origin.of(origin.parse(row.source), row.session, row.server),
      )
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
    channels_sql.remove_session(db: connection, table: table, session: session)
  })
}

/// Records where a pair's listener stands, for `subscriptions()` to show.
pub fn report(
  scope: storage.Storage,
  session: String,
  server: Origin,
  status: Status,
  detail: Option(String),
) -> Result(Nil, String) {
  use table <- result.try(table(origin.source(server)))
  use connection <- storage.writing(scope)
  channels_sql.report(
    db: connection,
    table: table,
    status: status_name(status),
    detail: detail,
    session: session,
    server: server.server,
  )
  |> result.replace(Nil)
}

/// The inbox group of `server`'s events: a configured server's as every
/// build files it, and an editor's under a prefix of its own.
fn group(source: Source, server: String) -> String {
  case source {
    origin.Configured -> "mcp-channel:" <> server
    origin.Editor -> "mcp-editor-channel:" <> server
  }
}

/// The table `source`'s subscriptions are kept in.
fn table(source: Source) -> Result(identifier.Identifier, String) {
  identifier.parse(case source {
    origin.Configured -> "mcp_channel_subscriptions"
    origin.Editor -> "mcp_editor_channel_subscriptions"
  })
}

/// Posts one channel event to `session` as external conversation from
/// `server`, and holds its group for `debounce_ms` in the same transaction,
/// so the session never reads an event before its quiet window is set.
/// Ok(False), storing nothing, when the session no longer subscribes or no
/// longer takes MCP events. A full inbox is the error.
pub fn post(
  scope: storage.Storage,
  inbox: input.Inbox,
  deliverable: Deliverable,
  session: String,
  server: Origin,
  body: String,
  debounce_ms: Int,
) -> Result(Bool, String) {
  let source = origin.source(server)
  let group = group(source, server.server)
  use connection <- storage.writing(scope)
  use <- storage.transaction(connection)
  use held <- result.try(channels_sql.held(
    db: connection,
    session: session,
    source: origin.name(source),
    server: server.server,
  ))
  use <- bool.guard(
    held == [] || !deliverable(connection, session, source),
    Ok(False),
  )
  use _ <- result.try(
    inbox.post_in(
      connection,
      input.Input(
        to: session,
        // The server, not a person, sent this: it is external conversation.
        from: input.Outside("mcp"),
        kind: letter.Event,
        text: body,
        display: body,
        delivery: letter.AfterTurn,
        // Inbox keys are remembered for good, so a counter that restarts
        // with the daemon would repeat one and lose the event.
        key: input.Filed("mcp-channel:" <> ids.random_hex(16), group),
      ),
    )
    |> result.map_error(input.refused_text),
  )
  case debounce_ms {
    0 -> Ok(True)
    ms ->
      inbox.defer_events_in(connection, session, group, input.Debounce(ms))
      |> result.replace(True)
  }
}
