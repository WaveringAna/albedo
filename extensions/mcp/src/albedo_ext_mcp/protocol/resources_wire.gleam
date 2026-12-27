//// One resource update as a session reads it, and which subscriptions it
//// reaches. A server names the resource it changed in
//// `notifications/resources/updated` (2026-07-28 server/resources,
//// "Subscriptions"); the session is woken with the server and that URI, the
//// way albedo's other external events read, and reads the content itself:
////
////     [mcp:server uri="file:///project/config.json"]
////     resource updated
////
//// A URI is untrusted server data or a session's own choice: `valid` bounds
//// both before anything keeps one, and the header keeps it on one line.

import albedo_ext_mcp/protocol/channels_wire
import gleam/bool
import gleam/string

/// Bytes of the longest URI a session may subscribe to or an update may name.
const uri_limit = 2048

/// Whether `uri` may be kept: not empty, within `uri_limit` bytes, and on one
/// line.
pub fn valid(uri: String) -> Bool {
  uri != ""
  && string.code_unit_size(uri) <= uri_limit
  && !string.contains(uri, "\n")
  && !string.contains(uri, "\r")
}

/// Whether an update to `updated` reaches a subscription to `watched`: the
/// same URI, or one under it, since an update "might be a sub-resource of
/// the one that the client actually subscribed to" (2026-07-28 schema,
/// ResourceUpdatedNotificationParams).
pub fn covers(watched: String, updated: String) -> Bool {
  updated == watched || string.starts_with(updated, directory(watched))
}

fn directory(uri: String) -> String {
  use <- bool.guard(string.ends_with(uri, "/"), uri)
  uri <> "/"
}

/// What the session reads when `uri` on `server` changed.
pub fn render(server: String, uri: String) -> String {
  channels_wire.render(
    server,
    channels_wire.Event("resource updated", [#("uri", uri)]),
  )
}
