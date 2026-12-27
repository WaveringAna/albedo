//// Where MCP sign-in records live in creds.json, and how one changes under
//// the settings lock. A configured server's record is mcp.<server>.oauth, and
//// its `resource` is the exact server URL it belongs to, so a record another
//// URL left is never sent anywhere. An editor server's is
//// mcp_editor.<identity>: one per workspace and canonical server URL, the
//// digest of both, so no server name can shadow it, sessions of one
//// workspace share it, and another workspace never reads or changes it. Two
//// spellings of one canonical URL are one sign-in.

import albedo_bytes/digest
import albedo_bytes/term
import albedo_clock
import albedo_ext_mcp/oauth/oauth_protocol.{
  type Failure, type Object, Broken, Failed,
} as protocol
import albedo_file
import albedo_sdk/credentials
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The most editor MCP servers whose sign-ins creds.json keeps.
pub const editor_cap = 256

/// Where one server's sign-in record lives.
pub type Store {
  /// A configured server's, which `guard` says how to check before a write.
  Configured(name: String, guard: Guard)
  /// An editor server's, by the session's workspace and the server's URL.
  Editor(workspace: String, url: String)
}

/// Whether a write to a configured server's record must confirm `name` is
/// still configured with the URL in `extensions.json`. Live connections
/// require it so a stale client cannot clobber a newer URL's sign-in;
/// `PATCH /settings/mcp` candidate probes skip it because they run before
/// `extensions.json` is written.
pub type Guard {
  RequireConfigured
  Candidate
}

/// The secrets that hold `store`'s record: a configured server's saved
/// secrets, or an editor server's record as their `oauth` member.
pub fn secrets(home: String, store: Store) -> Result(Dynamic, Nil) {
  case store {
    Configured(name:, ..) -> {
      use servers <- result.try(
        credentials.mcp_secrets(home) |> result.replace_error(Nil),
      )
      dict.get(servers, name)
    }
    Editor(..) -> {
      use key <- result.try(editor_key(store))
      use entries <- result.try(
        credentials.mcp_editor_secrets(home) |> result.replace_error(Nil),
      )
      dict.get(entries, key) |> result.map(wrapped)
    }
  }
}

/// The `mcp_editor` key of an editor sign-in: the hex SHA-256 of its
/// workspace and canonical server URL. The refresh lock is named by it too.
pub fn editor_key(store: Store) -> Result(String, Nil) {
  case store {
    Editor(workspace:, url:) -> {
      use canonical <- result.map(protocol.canonical(url))
      digest.hex(
        digest.sha256(bit_array.from_string(workspace <> "\n" <> canonical)),
      )
    }
    Configured(..) -> Error(Nil)
  }
}

fn wrapped(record: Dynamic) -> Dynamic {
  protocol.to_dynamic(dict.from_list([#("oauth", record)]))
}

/// The sign-in record of `store` when it belongs to `url`.
pub fn record(home: String, store: Store, url: String) -> Option(Object) {
  secrets(home, store) |> result.try(owned(store, _, url)) |> option.from_result
}

/// The `oauth` record in one server's secrets when it belongs to `url`: a
/// configured server's names that URL exactly, an editor server's its
/// canonical form.
pub fn owned(
  store: Store,
  secrets: Dynamic,
  url: String,
) -> Result(Object, Nil) {
  use saved <- result.try(
    decode.run(secrets, decode.at(["oauth"], protocol.object_decoder()))
    |> result.replace_error(Nil),
  )
  case protocol.text(saved, "resource") {
    Some(resource) if resource == url -> Ok(saved)
    Some(resource) ->
      case store, protocol.canonical(resource), protocol.canonical(url) {
        Editor(..), Ok(left), Ok(right) if left == right -> Ok(saved)
        _, _, _ -> Error(Nil)
      }
    None -> Error(Nil)
  }
}

/// The file whose lock makes one server's refreshes single-flight.
pub fn lock(home: String, store: Store) -> String {
  let name = case store, editor_key(store) {
    Configured(name:, ..), _ -> name
    Editor(..), Ok(key) -> "editor-" <> key
    Editor(url:, ..), Error(Nil) ->
      "editor-" <> digest.hex(digest.sha256(bit_array.from_string(url)))
  }
  albedo_file.join(home, "mcp-oauth/" <> name)
}

/// Replaces the record with `change(current)` under the settings lock. A
/// record for another URL is started afresh.
pub fn update(
  home: String,
  store: Store,
  url: String,
  change: fn(Object) -> Object,
) -> Result(Nil, String) {
  update_checked(home, store, url, fn(_, current) { Ok(change(current)) })
}

/// `update` whose `change` also reads the server's secrets as they are under
/// the lock, and writes nothing when it returns an Error.
pub fn update_checked(
  home: String,
  store: Store,
  url: String,
  change: fn(Dynamic, Object) -> Result(Object, String),
) -> Result(Nil, String) {
  update_checked_with(home, store, url, fn(secrets, current) {
    change(secrets, current) |> result.map(fn(next) { #(next, Nil) })
  })
}

/// `update_checked` whose `change` also returns an outcome, which this
/// returns once the write is committed.
pub fn update_checked_with(
  home: String,
  store: Store,
  url: String,
  change: fn(Dynamic, Object) -> Result(#(Object, a), String),
) -> Result(a, String) {
  case store {
    Configured(name, guard) -> update_configured(home, name, guard, url, change)
    Editor(..) -> update_editor(home, store, url, change)
  }
}

fn update_configured(
  home: String,
  name: String,
  guard: Guard,
  url: String,
  change: fn(Dynamic, Object) -> Result(#(Object, a), String),
) -> Result(a, String) {
  credentials.update_section_with(home, "mcp", fn(servers) {
    use _ <- result.try(case guard {
      RequireConfigured -> still_configured(home, name, url)
      Candidate -> Ok(Nil)
    })
    use secrets <- result.try(
      dict.get(servers, name)
      |> result.unwrap(protocol.to_dynamic(dict.new()))
      |> decode.run(protocol.object_decoder())
      |> result.replace_error("invalid settings"),
    )
    let secrets_value = protocol.to_dynamic(secrets)
    let current = current(Configured(name, guard), secrets_value, url)
    use #(next, outcome) <- result.try(change(secrets_value, current))
    case next == current {
      True -> Ok(#(servers, outcome))
      False -> {
        let secrets = dict.insert(secrets, "oauth", protocol.to_dynamic(next))
        Ok(#(dict.insert(servers, name, protocol.to_dynamic(secrets)), outcome))
      }
    }
  })
}

fn update_editor(
  home: String,
  store: Store,
  url: String,
  change: fn(Dynamic, Object) -> Result(#(Object, a), String),
) -> Result(a, String) {
  use key <- result.try(
    editor_key(store) |> result.replace_error("the MCP server URL is invalid"),
  )
  credentials.update_section_with(home, "mcp_editor", fn(entries) {
    let secrets =
      dict.get(entries, key)
      |> result.unwrap(protocol.to_dynamic(dict.new()))
      |> wrapped
    let current = current(store, secrets, url)
    use #(next, outcome) <- result.try(change(secrets, current))
    case next == current {
      True -> Ok(#(entries, outcome))
      False ->
        put_editor(entries, key, next)
        |> result.map(fn(entries) { #(entries, outcome) })
    }
  })
}

/// The record in `secrets` that belongs to `url`, else a new one asking for a
/// sign-in.
fn current(store: Store, secrets: Dynamic, url: String) -> Object {
  case owned(store, secrets, url) {
    Ok(current) -> current
    Error(Nil) ->
      dict.from_list([
        #("resource", dynamic.string(url)),
        #("state", dynamic.string("needs_sign_in")),
      ])
  }
}

/// The `mcp_editor` section with `record` at `key`, stamped with when it
/// changed. A new key past `editor_cap` evicts the entries changed longest
/// ago that are not signed in; when every one is, nothing is written.
pub fn put_editor(
  entries: Dict(String, Dynamic),
  key: String,
  record: Object,
) -> Result(Dict(String, Dynamic), String) {
  let record =
    dict.insert(record, "updated", dynamic.int(albedo_clock.system_ms()))
  use room <- result.map(case dict.has_key(entries, key) {
    True -> Ok(entries)
    False -> room(entries)
  })
  dict.insert(room, key, protocol.to_dynamic(record))
}

/// `entries` with fewer than `editor_cap` members.
fn room(
  entries: Dict(String, Dynamic),
) -> Result(Dict(String, Dynamic), String) {
  use <- bool.guard(when: dict.size(entries) < editor_cap, return: Ok(entries))
  let evictable =
    dict.to_list(entries)
    |> list.filter_map(fn(entry) {
      case signed_in(entry.1) {
        True -> Error(Nil)
        False -> Ok(#(entry.0, updated(entry.1)))
      }
    })
    |> list.sort(fn(left, right) { int.compare(left.1, right.1) })
  case evictable {
    [#(oldest, _), ..] -> room(dict.delete(entries, oldest))
    [] ->
      Error(
        "albedo keeps the sign-ins of at most "
        <> int.to_string(editor_cap)
        <> " editor MCP servers, and every one is signed in",
      )
  }
}

fn signed_in(entry: Dynamic) -> Bool {
  decode.run(entry, decode.at(["state"], decode.string)) == Ok("signed_in")
}

fn updated(entry: Dynamic) -> Int {
  decode.run(entry, decode.at(["updated"], decode.int)) |> result.unwrap(0)
}

/// Ok while the server `store` names still has `url`: a configured server's
/// connection built for an earlier configuration must not write the sign-in
/// of the current one. An editor server's record is keyed by its URL, so it
/// always does.
pub fn still_current(
  home: String,
  store: Store,
  url: String,
) -> Result(Nil, String) {
  case store {
    Configured(name:, ..) -> still_configured(home, name, url)
    Editor(..) -> Ok(Nil)
  }
}

/// Drops an editor server's sign-in: what the user asks for when signing
/// out. True when there was one.
pub fn forget_editor(home: String, store: Store) -> Result(Bool, String) {
  use key <- result.try(
    editor_key(store) |> result.replace_error("the MCP server URL is invalid"),
  )
  credentials.update_section_with(home, "mcp_editor", fn(entries) {
    Ok(#(dict.delete(entries, key), dict.has_key(entries, key)))
  })
}

/// Ok while `name` is still configured with `url`. `update_configured` asks
/// this under the settings lock that also guards `extensions.json`.
fn still_configured(
  home: String,
  name: String,
  url: String,
) -> Result(Nil, String) {
  case server_url(home, Configured(name, RequireConfigured)) {
    Ok(#(configured, _)) if configured == url -> Ok(Nil)
    Ok(_) ->
      Error(
        "MCP server configuration changed; reload before updating its sign-in",
      )
    Error(Failed(reason)) -> Error(reason)
    Error(Broken) -> Error("could not read MCP server configuration")
  }
}

/// The server's URL and the protocol version its settings pin, if any. An
/// editor server's settings pin none.
pub fn server_url(
  home: String,
  store: Store,
) -> Result(#(String, Option(String)), Failure) {
  case store {
    Editor(url:, ..) -> Ok(#(url, None))
    Configured(name:, ..) -> configured_url(home, name)
  }
}

fn configured_url(
  home: String,
  name: String,
) -> Result(#(String, Option(String)), Failure) {
  use mcp <- result.try(
    settings.read_extension_section(home, "mcp")
    |> result.replace_error(Broken),
  )
  use servers <- result.try(case dict.get(mcp, "servers") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, protocol.object_decoder())
      |> result.replace_error(Broken)
  })
  case dict.get(servers, name) {
    Error(Nil) -> Error(Failed("no MCP server is named " <> name))
    Ok(server) ->
      case server == term.json_null() {
        True -> Error(Failed("no MCP server is named " <> name))
        False ->
          case decode.run(server, http_server_decoder()) {
            Ok(#(url, True, pinned)) -> Ok(#(url, pinned))
            Ok(#(_, False, _)) ->
              Error(Failed("OAuth sign-in is disabled for this server"))
            Error(_) -> Error(Failed("only HTTP MCP servers sign in"))
          }
      }
  }
}

fn http_server_decoder() -> decode.Decoder(#(String, Bool, Option(String))) {
  use kind <- decode.field("type", decode.string)
  use url <- decode.field("url", decode.string)
  use oauth <- decode.optional_field("oauth", True, decode.bool)
  use pinned <- decode.optional_field(
    "protocolVersion",
    None,
    decode.optional(decode.string),
  )
  case kind {
    "http" -> decode.success(#(url, oauth, pinned))
    _ -> decode.failure(#(url, oauth, pinned), "HTTP server")
  }
}
