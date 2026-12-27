//// Each MCP server's saved secrets. They never enter extension settings,
//// prompt context, or API responses. They live in the `mcp` section of
//// creds.json. A missing file means no saved secrets, and a file others can
//// read is an error.

import albedo_file
import albedo_file/info
import albedo_sdk/credentials
import albedo_sdk/settings
import albedo_sdk/settings_store
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/int

/// The store's own bound on `creds.json`, which every extension writes to.
const max_bytes = settings_store.document_bytes

/// `name`'s secrets in this daemon's home.
pub fn server(name: String) -> Result(Dynamic, String) {
  server_at(settings.home(), name)
}

/// `name`'s secrets in `home`: an empty object when it has none.
pub fn server_at(home: String, name: String) -> Result(Dynamic, String) {
  case info.read_link(albedo_file.join(home, "creds.json")) {
    Error(info.Missing) -> Ok(empty())
    Ok(info.Info(kind: info.Regular, size:, mode:, ..)) if size <= max_bytes ->
      case int.bitwise_and(mode, 0o077) {
        0 -> saved(home, name)
        _ -> Error(unsafe_file)
      }
    _ -> Error(unsafe_file)
  }
}

const unsafe_file = "creds.json must be a regular 0600 file under ~/.albedo"

fn saved(home: String, name: String) -> Result(Dynamic, String) {
  case credentials.mcp_secrets(home) {
    Ok(servers) ->
      case dict.get(servers, name) {
        Ok(secrets) -> Ok(secrets)
        Error(Nil) -> Ok(empty())
      }
    Error(_) -> Error("invalid creds.json")
  }
}

fn empty() -> Dynamic {
  dynamic.properties([])
}
