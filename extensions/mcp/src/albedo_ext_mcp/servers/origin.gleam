//// Where a subscription's MCP server is defined: the daemon's MCP settings,
//// which every session shares, or the overlay one session's ACP editor
//// supplies. A subscription is its session's, its source's and its server
//// name's, so a session may hold one name from each source. Each kind keeps
//// configured servers' subscriptions in its own table and editors' in a
//// table of their own, so a build that knows no editor never reads one.

import albedo_sdk/selection
import albedo_sdk/storage
import gleam/list

/// Which definitions a subscription's server name is read from.
pub type Source {
  /// The `mcp` settings, delivered while the session takes `mcp`.
  Configured
  /// The session's editor overlay, delivered while it takes `editor-mcp`.
  Editor
}

/// One server a listener opens.
pub type Origin {
  /// A configured server, which every session watching it shares.
  ConfiguredServer(server: String)
  /// The server `session`'s editor supplies under `server`.
  EditorServer(server: String, session: String)
}

/// The server `session`'s subscription names from `source`.
pub fn of(source: Source, session: String, server: String) -> Origin {
  case source {
    Configured -> ConfiguredServer(server)
    Editor -> EditorServer(server, session)
  }
}

pub fn source(origin: Origin) -> Source {
  case origin {
    ConfiguredServer(_) -> Configured
    EditorServer(..) -> Editor
  }
}

/// `configured` or `editor`, the constant `source` a ledger read gives each
/// table's rows.
pub fn name(source: Source) -> String {
  case source {
    Configured -> "configured"
    Editor -> "editor"
  }
}

/// The sources whose subscriptions `source`'s routes list and remove for
/// `session`: its own while the session has its extension on, and the
/// other's while it has the other's off. The saved selection decides both,
/// so each source's rows have one route at a time, even while the session
/// still runs routes its next reload replaces.
pub fn served(
  scope: storage.Storage,
  session: String,
  source: Source,
) -> List(Source) {
  list.filter([source, other(source)], fn(each) {
    selection.session_enabled(scope, session, extension(each))
    == { each == source }
  })
}

fn other(source: Source) -> Source {
  case source {
    Configured -> Editor
    Editor -> Configured
  }
}

/// What a subscription of `source` reports while the session has its
/// extension off, as the other source's routes list it.
pub fn turned_off(source: Source) -> String {
  "this session has "
  <> extension(source)
  <> " turned off, so nothing is delivered; unsubscribe removes it. With "
  <> extension(other(source))
  <> " off too it is not listed until either is on again"
}

/// The source a name from `name` stands for.
pub fn parse(name: String) -> Source {
  case name {
    "editor" -> Editor
    _ -> Configured
  }
}

/// The extension whose selection decides whether a session takes this
/// source's deliveries.
pub fn extension(source: Source) -> String {
  case source {
    Configured -> "mcp"
    Editor -> "editor-mcp"
  }
}

/// The prefix of the source's routes: `mcp` or `editor_mcp`.
pub fn routes(source: Source) -> String {
  case source {
    Configured -> "mcp"
    Editor -> "editor_mcp"
  }
}
