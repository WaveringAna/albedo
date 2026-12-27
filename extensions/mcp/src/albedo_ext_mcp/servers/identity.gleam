//// The session an MCP client works for, as it names itself to a server.

import albedo_ext_mcp/client.{type Identity}
import albedo_sdk/sessions
import albedo_sdk/storage
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}

/// `id` with the name the session goes by now, which is empty when the
/// session has no row or its names cannot be read. `None` when `id` is empty.
pub fn of(db: storage.Storage, id: String) -> Option(Identity) {
  use <- bool.guard(when: id == "", return: None)
  let name = case sessions.names(db, [id]) {
    Ok(names) ->
      list.first(names) |> option.from_result |> option.map(sessions.label)
    Error(_) -> None
  }
  Some(client.identity(id, option.unwrap(name, "")))
}
