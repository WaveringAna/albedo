//// Where a session works: a directory on the daemon's own machine, or one on
//// another host reached over ssh or the mesh. See robot-docs/workspaces.md.
////
//// A local location is a plain path, stored exactly as workspaces always
//// were. Remote locations are `[user@]host:/abs/path` over ssh or
//// `iroh://machine-id/abs/path` on the mesh. A stored location uses the
//// machine id, never an alias that could name another machine later.
////
//// This module is the value and its spelling, and reads nothing. Checking a
//// workspace exists, resolving a remote `~`, and asking ssh config which user
//// it picks for a host are the host's (core's `locations`, and the `hosts`
//// capability it builds).

import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Location {
  Local(path: String)
  Remote(user: Option(String), host: String, path: String)
}

pub type Failure {
  Invalid(detail: String)
  Unavailable(detail: String)
}

/// A workspace as a client or the store spells it. Anything starting with `/`
/// or `~` (the daemon's home) is local and kept verbatim; existence is the
/// caller's question.
pub fn parse(text: String) -> Result(Location, String) {
  case text {
    "" -> Error("workspace is empty")
    "/" <> _ | "~" <> _ -> Ok(Local(text))
    "iroh://" <> rest -> {
      let invalid = "expected iroh://machine-id/absolute/path"
      use #(id, path) <- result.try(
        string.split_once(rest, "/") |> result.replace_error(invalid),
      )
      case mesh_endpoint(id) {
        True -> Ok(Remote(None, "iroh://" <> id, normalise_absolute_path(path)))
        False -> Error(invalid)
      }
    }
    "ssh://" <> _ -> Error("expected [user@]host:/absolute/path")
    _ -> remote(text)
  }
}

pub fn require_local(text: String, feature: String) -> Result(Nil, String) {
  use at <- result.try(parse(text))
  case at {
    Local(_) -> Ok(Nil)
    Remote(..) -> Error(feature <> " require a local workspace")
  }
}

pub fn mesh_endpoint(id: String) -> Bool {
  string.code_unit_size(id) == 64
  && string.lowercase(id) == id
  && result.is_ok(bit_array.base16_decode(id))
}

fn remote(text: String) -> Result(Location, String) {
  let #(user, rest) = case string.split_once(text, "@") {
    Ok(#(user, rest)) ->
      case string.contains(user, "/") || string.contains(user, ":") {
        True -> #(None, text)
        False -> #(Some(user), rest)
      }
    Error(_) -> #(None, text)
  }
  use #(host, path) <- result.try(case rest {
    "[" <> bracketed ->
      case string.split_once(bracketed, "]:") {
        Ok(split) -> Ok(split)
        Error(_) -> Error("expected [address]:/path after the host")
      }
    _ ->
      string.split_once(rest, ":")
      |> result.replace_error(
        "workspace must be an absolute path or host:/absolute/path",
      )
  })
  use _ <- result.try(case string.contains(host, "/") {
    True -> Error("workspace must be an absolute path or host:/absolute/path")
    False -> Ok(Nil)
  })
  use host <- result.try(case rest {
    "[" <> _ -> address(host)
    _ -> name("host", host)
  })
  use user <- result.try(case user {
    Some(user) -> name("user", user) |> result.map(Some)
    None -> Ok(None)
  })
  case path {
    "/" <> _ -> Ok(Remote(user, host, normalise_absolute_path(path)))
    "~" <> _ ->
      Error(
        "a path on "
        <> host
        <> " must be absolute: ~ there is only resolved when a session is created or moved there",
      )
    _ -> Error("a path on " <> host <> " must be absolute")
  }
}

/// A user or host name ssh takes as one: starting with a letter or digit, so
/// never an option, and without spaces.
fn name(what: String, value: String) -> Result(String, String) {
  let starts =
    string.first(value)
    |> result.map(string.contains(alphanumeric, _))
    |> result.unwrap(False)
  let spaced = list.any([" ", "\t", "\n", "\r", "@"], string.contains(value, _))
  case starts && !spaced {
    True -> Ok(value)
    False -> Error("not a valid " <> what <> " name: " <> value)
  }
}

/// A bracketed IPv6 address.
fn address(value: String) -> Result(String, String) {
  let valid =
    value != ""
    && list.all(string.to_graphemes(value), string.contains(
      "0123456789abcdefABCDEF:.",
      _,
    ))
  case valid {
    True -> Ok(value)
    False -> Error("not a valid address: [" <> value <> "]")
  }
}

const alphanumeric =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

/// Normalize an absolute POSIX path lexically without resolving filesystem links.
pub fn normalise_absolute_path(path: String) -> String {
  let parts =
    string.split(path, "/")
    |> list.fold([], fn(parts, part) {
      case part {
        "" | "." -> parts
        ".." -> list.drop(parts, 1)
        _ -> [part, ..parts]
      }
    })
  "/" <> string.join(list.reverse(parts), "/")
}

/// The connection target: `[user@]host` (IPv6 bare) or `iroh://machine-id`.
pub fn ssh_target(location: Location) -> Result(String, Nil) {
  case location {
    Local(_) -> Error(Nil)
    Remote(Some(user), host, _) -> Ok(user <> "@" <> host)
    Remote(None, host, _) -> Ok(host)
  }
}

/// The stored, canonical spelling.
pub fn to_string(location: Location) -> String {
  case location {
    Local(path) -> path
    Remote(None, "iroh://" <> id, path) -> "iroh://" <> id <> path
    Remote(user, host, path) -> {
      let host = case string.contains(host, ":") {
        True -> "[" <> host <> "]"
        False -> host
      }
      case user {
        Some(user) -> user <> "@" <> host <> ":" <> path
        None -> host <> ":" <> path
      }
    }
  }
}

/// How a client shows the host: the alias, with `user@` only when it differs
/// from the user ssh would pick for it anyway, which `configured_user`
/// answers for a host (`Error(Nil)` when it cannot tell, and then the user
/// stays).
pub fn label(
  location: Location,
  configured_user: fn(String) -> Result(String, Nil),
) -> Option(String) {
  case location {
    Local(_) -> None
    Remote(None, host, _) -> Some(host)
    Remote(Some(user), host, _) ->
      case configured_user(host) {
        Ok(default) if default == user -> Some(host)
        _ -> Some(user <> "@" <> host)
      }
  }
}
