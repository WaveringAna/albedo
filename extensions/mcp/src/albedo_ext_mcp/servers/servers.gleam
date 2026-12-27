//// One configured MCP server's settings: name, URL, and socket-path rules,
//// saved-settings validation, the fingerprint that keys its saved catalogue,
//// and the client transport its configuration and secrets describe.
//// Environment references resolve when a transport is built, never during
//// validation.

import albedo_bytes/digest
import albedo_bytes/term
import albedo_bytes/term_codec
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/oauth/editor_oauth
import albedo_ext_mcp/oauth/oauth_discovery
import albedo_file
import albedo_file/info as file_info
import albedo_http
import albedo_ports/subprocess
import albedo_sdk/editor_mcp
import albedo_sdk/priv
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

const default_startup_ms = 20_000

const default_call_ms = 60_000

/// How long a call may keep running while its server reports progress, when
/// the server's settings name no `maxCallTimeoutMs`.
const default_max_call_ms = 3_600_000

const default_retry_ms = 30_000

/// The probe interval of servers whose settings name none, such as an
/// editor's.
pub fn default_retry() -> Int {
  default_retry_ms
}

/// Daemon variables a stdio server keeps. Every other one is unset.
const safe_environment = [
  "HOME", "PATH", "TMPDIR", "TEMP", "TMP", "SystemRoot", "WINDIR",
]

const invalid_settings = "invalid MCP name, transport references, or credentials"

/// Why no transport is built from a definition without the shape validation
/// requires, such as one edited by hand.
const invalid_definition = "the MCP server's saved definition is invalid"

/// Bytes a unix socket path may take, with its NUL. A server's socket meets
/// the bound the kernel's own sockets meet, the smaller `sun_path` of the
/// systems albedo runs on.
const sun_path = 104

/// Server names are 1 to 64 bytes of letters, digits, `_` and `-`, starting
/// with a letter or digit.
pub fn valid_name(name: String) -> Bool {
  case bit_array.from_string(name) {
    <<first, rest:bytes>> ->
      string.code_unit_size(name) <= 64
      && alphanumeric(first)
      && all_bytes(rest, fn(byte) {
        alphanumeric(byte) || byte == 0x5F || byte == 0x2D
      })
    _ -> False
  }
}

/// A timeout or retry in milliseconds: a whole number from 1 to 3,600,000.
fn positive_ms(value: Dynamic) -> Result(Int, Nil) {
  case decode.run(value, decode.int) {
    Ok(ms) if ms > 0 && ms <= 3_600_000 -> Ok(ms)
    _ -> Error(Nil)
  }
}

/// The startup and call timeouts of a server's configuration.
pub fn timeouts(config: Dynamic) -> Result(#(Int, Int), Nil) {
  use startup <- result.try(
    positive_ms(member(
      config,
      "startupTimeoutMs",
      dynamic.int(default_startup_ms),
    )),
  )
  use call <- result.try(
    positive_ms(member(config, "callTimeoutMs", dynamic.int(default_call_ms))),
  )
  Ok(#(startup, call))
}

/// The longest a call to a server may run while it reports progress: its
/// `maxCallTimeoutMs`, or the default when the settings name none.
pub fn call_ceiling(config: Dynamic) -> Int {
  member(config, "maxCallTimeoutMs", dynamic.int(default_max_call_ms))
  |> positive_ms
  |> result.unwrap(default_max_call_ms)
}

/// Whether albedo opens a server at `url` (`oauth_protocol.url_allowed`).
/// A saved definition is valid with any `oauth.plain_url`, so a server
/// whose URL albedo no longer opens can still be listed, disabled, signed
/// out and removed; a URL a settings change sets must pass this.
pub fn url_allowed(url: String) -> Bool {
  oauth.url_allowed(url)
}

/// Whether `path` names a unix socket another program answers on: absolute,
/// shorter than `sun_path` bytes with its NUL, and without a NUL of its own.
pub fn socket_allowed(path: String) -> Bool {
  string.starts_with(path, "/")
  && string.code_unit_size(path) < sun_path
  && !string.contains(path, "\u{0}")
}

/// Names one server's configuration and credentials, so a saved catalogue
/// is only trusted for the setup that produced it. Left out are a sign-in's
/// tokens, which change on every refresh; the issuer a configured client's
/// first sign-in binds it to, which says where the client is used; the
/// `tools` class, which changes how a catalogue is shown, not what it is;
/// `channel`, which asks for a listener that keeps a server's own
/// connection, not for a different catalogue; and the `protocolVersion`
/// pin, which only chooses where a sign-in looks: the client offers its own
/// versions either way.
pub fn fingerprint(
  config: Dynamic,
  secrets: Dynamic,
) -> Result(String, String) {
  use config <- result.try(
    decode.run(config, native_map())
    |> result.replace_error("MCP server entry must be an object"),
  )
  use secrets <- result.try(
    decode.run(secrets, native_map())
    |> result.replace_error("MCP server entry must be an object"),
  )
  let server =
    config
    |> dict.delete(dynamic.string("tools"))
    |> dict.delete(dynamic.string("channel"))
    |> dict.delete(dynamic.string("protocolVersion"))
    |> from_map
  let stable =
    dict.delete(secrets, dynamic.string("oauth"))
    |> without_binding
    |> from_map
  term_codec.encode_deterministic(#(server, stable))
  |> digest.sha256
  |> digest.hex
  |> Ok
}

/// Secrets without their configured client's issuer. A client without one
/// is left as it is, so its fingerprint is the one it had before clients
/// were bound.
fn without_binding(secrets: Dict(Dynamic, Dynamic)) -> Dict(Dynamic, Dynamic) {
  let key = dynamic.string("oauthClient")
  let issuer = dynamic.string("issuer")
  case dict.get(secrets, key) |> result.try(client_fields) {
    Ok(client) ->
      case dict.has_key(client, issuer) {
        True -> dict.insert(secrets, key, from_map(dict.delete(client, issuer)))
        False -> secrets
      }
    Error(Nil) -> secrets
  }
}

fn client_fields(client: Dynamic) -> Result(Dict(Dynamic, Dynamic), Nil) {
  decode.run(client, native_map()) |> result.replace_error(Nil)
}

/// Checks saved transport references and a secrets patch without resolving
/// environment variables or starting a client.
pub fn validate_settings(
  name: String,
  server: Option(Dynamic),
  secret: Dynamic,
) -> Result(Nil, String) {
  {
    use <- check(valid_name(name))
    use _ <- result.try(case server {
      None -> Ok(Nil)
      Some(config) -> validate_server(config)
    })
    use secret <- result.try(object(secret))
    dict.to_list(secret)
    |> list.try_each(fn(entry) { validate_secret(entry.0, entry.1) })
  }
  |> result.replace_error(invalid_settings)
}

fn validate_server(config: Dynamic) -> Result(Nil, Nil) {
  use fields <- result.try(object(config))
  let get = fn(key, default) { dict.get(fields, key) |> result.unwrap(default) }
  use _ <- result.try(
    decode.run(get("enabled", dynamic.bool(True)), decode.bool)
    |> result.replace_error(Nil),
  )
  // A server may ask for its Claude Code channel, which keeps a listener of
  // its own; it is off unless the saved settings say otherwise.
  use _ <- result.try(
    decode.run(get("channel", dynamic.bool(False)), decode.bool)
    |> result.replace_error(Nil),
  )
  use oauth <- result.try(
    decode.run(get("oauth", dynamic.bool(True)), decode.bool)
    |> result.replace_error(Nil),
  )
  let timeout = fn(key, default) { positive_ms(get(key, dynamic.int(default))) }
  use _ <- result.try(timeout("startupTimeoutMs", default_startup_ms))
  use call <- result.try(timeout("callTimeoutMs", default_call_ms))
  let ceiling_value = get("maxCallTimeoutMs", term.json_null())
  let ceiling_result = case ceiling_value == term.json_null() {
    True -> Ok(default_max_call_ms)
    False -> timeout("maxCallTimeoutMs", default_max_call_ms)
  }
  use ceiling <- result.try(ceiling_result)
  // A call's ceiling may not end it before its own idle wait would.
  use <- check(ceiling >= call)
  use _ <- result.try(
    list.try_each(["args", "enabledTools", "disabledTools"], fn(key) {
      let value = get(key, dynamic.list([]))
      case key == "enabledTools" && value == term.json_null() {
        True -> Ok(Nil)
        False -> strings(value) |> result.replace(Nil)
      }
    }),
  )
  use _ <- result.try(validate_transport(fields, oauth))
  use _ <- result.try(validate_references(get))
  use _ <- result.try(validate_pin(get("protocolVersion", term.json_null())))
  let variable = get("bearerTokenEnvVar", term.json_null())
  case variable == term.json_null() {
    True -> Ok(Nil)
    False -> {
      use name <- result.try(text(variable))
      check(valid_env_name(name), fn() { Ok(Nil) })
    }
  }
}

fn validate_transport(
  fields: dict.Dict(String, Dynamic),
  oauth: Bool,
) -> Result(Nil, Nil) {
  let get = fn(key, default) { dict.get(fields, key) |> result.unwrap(default) }
  case text(get("type", term.json_null())) {
    Ok("http") -> {
      use <- check(
        oauth || get("protocolVersion", term.json_null()) == term.json_null(),
      )
      use url <- result.try(text(get("url", term.json_null())))
      check(oauth.plain_url(url), fn() {
        unreferenced(fields, ["command", "socket"])
      })
    }
    Ok("stdio") -> {
      use <- check(oauth)
      use <- check(get("protocolVersion", term.json_null()) == term.json_null())
      use command <- result.try(text(get("command", term.json_null())))
      check(command != "", fn() { unreferenced(fields, ["url", "socket"]) })
    }
    Ok("socket") -> {
      use <- check(oauth)
      use <- check(get("protocolVersion", term.json_null()) == term.json_null())
      use path <- result.try(text(get("socket", term.json_null())))
      check(socket_allowed(path), fn() {
        unreferenced(fields, ["command", "url"])
      })
    }
    _ -> Error(Nil)
  }
}

/// The protocol version a server's settings pin, for a server whose sign-in
/// cannot learn it: only one that signs in at its origin.
fn validate_pin(pinned: Dynamic) -> Result(Nil, Nil) {
  use <- bool.guard(when: pinned == term.json_null(), return: Ok(Nil))
  use pinned <- result.try(text(pinned))
  check(list.contains(oauth_discovery.origin_sign_in_versions, pinned), fn() {
    Ok(Nil)
  })
}

fn validate_references(
  get: fn(String, Dynamic) -> Dynamic,
) -> Result(Nil, Nil) {
  list.try_each(["headers", "env"], fn(field) {
    use references <- result.try(object(get(field, dynamic.properties([]))))
    dict.to_list(references)
    |> list.try_each(fn(entry) {
      let #(target, reference) = entry
      use <- check(valid_target(field, target))
      case environment_name(reference), text(reference) {
        Ok(name), _ -> check(valid_env_name(name), fn() { Ok(Nil) })
        _, Ok(literal) ->
          check(field != "headers" || !has_newline(literal), fn() { Ok(Nil) })
        _, _ -> Error(Nil)
      }
    })
  })
}

/// A configured client: a text id, and an issuer, when saved, that is an
/// http(s) URL with a host.
fn validate_client(value: Dynamic) -> Result(Nil, Nil) {
  use client <- result.try(object(value))
  use id <- result.try(dict.get(client, "clientId"))
  use id <- result.try(text(id))
  use <- check(id != "")
  case dict.get(client, "issuer") {
    Ok(issuer) -> {
      use issuer <- result.try(text(issuer))
      check(oauth.plain_url(issuer), fn() { Ok(Nil) })
    }
    Error(Nil) -> Ok(Nil)
  }
}

fn validate_secret(field: String, value: Dynamic) -> Result(Nil, Nil) {
  let null = value == term.json_null()
  case field {
    "bearerToken" if null -> Ok(Nil)
    "bearerToken" -> {
      use token <- result.try(text(value))
      check(!has_newline(token), fn() { Ok(Nil) })
    }
    "oauth" -> object(value) |> result.replace(Nil)
    "oauthClient" -> validate_client(value)
    "headers" | "env" if null -> Ok(Nil)
    "headers" | "env" -> validate_secret_entries(field, value)
    _ -> Error(Nil)
  }
}

fn validate_secret_entries(field: String, value: Dynamic) -> Result(Nil, Nil) {
  use changes <- result.try(object(value))
  dict.to_list(changes)
  |> list.try_each(fn(entry) {
    let #(target, change) = entry
    use <- check(valid_target(field, target))
    case change == term.json_null(), text(change) {
      True, _ -> Ok(Nil)
      False, Ok(literal) ->
        check(field != "headers" || !has_newline(literal), fn() { Ok(Nil) })
      False, Error(Nil) -> Error(Nil)
    }
  })
}

/// A server entry names exactly one transport, so the references of another
/// one are refused.
fn unreferenced(
  fields: Dict(String, Dynamic),
  others: List(String),
) -> Result(Nil, Nil) {
  let named = fn(key) {
    case dict.get(fields, key) {
      Ok(value) -> value != term.json_null()
      Error(Nil) -> False
    }
  }
  check(!list.any(others, named), fn() { Ok(Nil) })
}

fn valid_target(field: String, target: String) -> Bool {
  case field {
    "headers" -> albedo_http.is_field_name(target)
    _ -> valid_env_name(target)
  }
}

/// The client's transport. An HTTP server without an authorization header
/// of its own may sign in with OAuth, unless its `oauth` is false; an
/// editor's server with one never does (`editor_oauth.refused`). A stdio
/// server runs through the launcher with only the safe daemon variables and
/// its own. A socket server names no program: the client connects to its path.
/// The error says why the definition cannot start on this host, such as a
/// command that is not on PATH or a variable that is not set.
pub fn transport(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
) -> Result(client.Transport, String) {
  transport_with(name, config, secrets, Auths(oauth.auth, fn(_) { Nil }))
}

/// `transport` for the servers of an editor overlay: the challenge one
/// answers while it has no sign-in goes to `remember(name, challenge)`.
pub fn editor_transport(
  remember: fn(String, editor_mcp.Challenge) -> Nil,
) -> fn(String, Dynamic, Dynamic) -> Result(client.Transport, String) {
  fn(name, config, secrets) {
    transport_with(name, config, secrets, Auths(oauth.auth, remember(name, _)))
  }
}

/// Transport for an unpublished `PATCH /settings/mcp` candidate probe.
pub fn candidate_transport(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
) -> Result(client.Transport, String) {
  transport_with(
    name,
    config,
    secrets,
    Auths(oauth.candidate_auth, fn(_) { Nil }),
  )
}

/// How an HTTP transport signs its requests: a configured server's sign-in
/// from `configured(home, name, url, sent)`, and where an editor server's
/// challenge goes while it has none.
type Auths {
  Auths(
    configured: fn(String, String, String, List(String)) -> client.Auth,
    remember: fn(editor_mcp.Challenge) -> Nil,
  )
}

fn transport_with(
  name: String,
  config: Dynamic,
  secrets: Dynamic,
  auths: Auths,
) -> Result(client.Transport, String) {
  use fields <- result.try(defined(object(config)))
  let kind = text(field_or(fields, "type", term.json_null()))
  let sent = sent(config, secrets)
  case kind {
    Ok("http") -> http_transport(name, False, fields, secrets, sent, auths)
    Ok("editor_http") ->
      http_transport(name, True, fields, secrets, sent, auths)
    Ok("stdio") -> stdio_transport(fields, secrets)
    Ok("socket") -> socket_transport(fields)
    _ -> Error(invalid_definition)
  }
}

/// What a server is sent that an error must not repeat: its header values,
/// with the credential after the scheme of one like `Bearer <token>`, its
/// environment values, and the query values of its URL as written and
/// decoded.
pub fn sent(config: Dynamic, secrets: Dynamic) -> List(String) {
  let fields = object(config) |> result.unwrap(dict.new())
  let headers =
    http_headers(fields, secrets)
    |> result.unwrap([])
    |> list.flat_map(fn(header) { [header.1, ..credential(header.1)] })
  let environment =
    environment(
      field_or(fields, "env", dynamic.properties([])),
      member(secrets, "env", dynamic.properties([])),
    )
    |> result.unwrap([])
    |> list.map(fn(variable) { variable.1 })
  let query =
    text(field_or(fields, "url", term.json_null()))
    |> result.try(uri.parse)
    |> result.try(fn(url) { option.to_result(url.query, Nil) })
    |> result.unwrap("")
    |> string.split("&")
    |> list.flat_map(query_values)
  list.flatten([headers, environment, query])
}

/// What follows a header value's first word, as `Bearer <token>` has it,
/// whatever spaces or tabs come between.
fn credential(value: String) -> List(String) {
  let words =
    string.replace(value, "\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  case words {
    [_scheme, _, ..] -> [string.join(list.drop(words, 1), " ")]
    _ -> []
  }
}

/// One query parameter's value as written and, when it decodes, decoded; a
/// parameter that does not decode keeps the others.
fn query_values(parameter: String) -> List(String) {
  let value = case string.split_once(parameter, "=") {
    Ok(#(_, value)) -> value
    Error(Nil) -> parameter
  }
  case uri.percent_decode(string.replace(value, "+", " ")) {
    Ok(decoded) if decoded != value -> [value, decoded]
    _ -> [value]
  }
}

/// A shape error as the reason a transport is not built.
fn defined(value: Result(a, Nil)) -> Result(a, String) {
  result.replace_error(value, invalid_definition)
}

fn field_or(
  fields: Dict(String, Dynamic),
  key: String,
  default: Dynamic,
) -> Dynamic {
  dict.get(fields, key) |> result.unwrap(default)
}

fn http_transport(
  name: String,
  editor: Bool,
  fields: Dict(String, Dynamic),
  secrets: Dynamic,
  sent: List(String),
  auths: Auths,
) -> Result(client.Transport, String) {
  use url <- result.try(
    defined(text(field_or(fields, "url", term.json_null()))),
  )
  use <- bool.guard(when: url == "", return: Error(invalid_definition))
  use <- bool.guard(when: !url_allowed(url), return: Error(oauth.url_refusal))
  use headers <- result.try(http_headers(fields, secrets))
  let authorised =
    list.any(headers, fn(header) {
      string.lowercase(header.0) == "authorization"
    })
  let oauth_off =
    field_or(fields, "oauth", dynamic.bool(True)) == dynamic.bool(False)
  let workspace =
    text(field_or(fields, "workspace", term.json_null())) |> result.unwrap("")
  let home = settings.home()
  Ok(
    client.Http(url, headers, case editor, authorised || oauth_off {
      True, True -> Some(editor_oauth.refused())
      True, False ->
        Some(editor_oauth.auth(home, workspace, url, sent, auths.remember))
      False, True -> None
      False, False -> Some(auths.configured(home, name, url, sent))
    }),
  )
}

/// An editor HTTP server's URL, and whether the editor gave it an
/// `Authorization` header.
pub fn editor_http(
  config: Dynamic,
  secrets: Dynamic,
) -> Result(#(String, Bool), Nil) {
  use fields <- result.try(object(config))
  use url <- result.try(text(field_or(fields, "url", term.json_null())))
  case text(field_or(fields, "type", term.json_null())) {
    Ok("editor_http") -> {
      let headers = object(member(secrets, "headers", dynamic.properties([])))
      Ok(#(
        url,
        result.unwrap(headers, dict.new()) |> dict.has_key("authorization"),
      ))
    }
    _ -> Error(Nil)
  }
}

fn stdio_transport(
  fields: Dict(String, Dynamic),
  secrets: Dynamic,
) -> Result(client.Transport, String) {
  use command <- result.try(
    defined(text(field_or(fields, "command", term.json_null()))),
  )
  use <- bool.guard(when: command == "", return: Error(invalid_definition))
  use arguments <- result.try(
    defined(strings(field_or(fields, "args", dynamic.list([])))),
  )
  let cwd = field_or(fields, "cwd", term.json_null())
  use cwd <- result.try(case cwd == term.json_null() {
    True -> Ok("")
    False -> defined(text(cwd))
  })
  use given <- result.try(environment(
    field_or(fields, "env", dynamic.properties([])),
    member(secrets, "env", dynamic.properties([])),
  ))
  use command <- result.try(executable(command))
  use python <- result.try(executable("python3"))
  use launcher <- result.try(
    launcher() |> result.replace_error("albedo's stdio launcher is missing"),
  )
  Ok(client.Stdio(
    python,
    [launcher, cwd, command, ..arguments],
    stdio_environment(given, safe_environment),
  ))
}

fn socket_transport(
  fields: Dict(String, Dynamic),
) -> Result(client.Transport, String) {
  use path <- result.try(
    defined(text(field_or(fields, "socket", term.json_null()))),
  )
  use <- bool.guard(
    when: !socket_allowed(path),
    return: Error(invalid_definition),
  )
  Ok(client.Socket(path))
}

/// The configured headers, resolved, then the saved ones, then a bearer
/// token. A later header replaces an earlier one of the same name.
fn http_headers(
  config: Dict(String, Dynamic),
  secrets: Dynamic,
) -> Result(List(#(String, String)), String) {
  use raw <- result.try(
    defined(object(
      dict.get(config, "headers") |> result.unwrap(dynamic.properties([])),
    )),
  )
  use resolved <- result.try(
    dict.fold(raw, Ok([]), fn(headers, name, reference) {
      use headers <- result.try(headers)
      use value <- result.try(reference_value(reference))
      set_header(headers, name, value)
    }),
  )
  use saved <- result.try(
    defined(object(member(secrets, "headers", dynamic.properties([])))),
  )
  use headers <- result.try(
    dict.fold(saved, Ok(resolved), fn(headers, name, value) {
      use headers <- result.try(headers)
      use value <- result.try(defined(text(value)))
      set_header(headers, name, value)
    }),
  )
  let variable =
    dict.get(config, "bearerTokenEnvVar") |> result.unwrap(term.json_null())
  let token = member(secrets, "bearerToken", term.json_null())
  case variable == term.json_null(), token == term.json_null() {
    True, True -> Ok(headers)
    False, True -> {
      use variable <- result.try(defined(text(variable)))
      use token <- result.try(required_env(variable))
      set_header(headers, "authorization", "Bearer " <> token)
    }
    True, False ->
      case text(token) {
        Ok(token) if token != "" ->
          set_header(headers, "authorization", "Bearer " <> token)
        _ -> Error(invalid_definition)
      }
    False, False -> Error(invalid_definition)
  }
}

fn set_header(
  headers: List(#(String, String)),
  name: String,
  value: String,
) -> Result(List(#(String, String)), String) {
  use <- bool.guard(
    when: !albedo_http.is_field_name(name) || has_newline(value),
    return: Error("the header " <> name <> " has a value that cannot be sent"),
  )
  Ok([#(name, value), ..list.filter(headers, fn(header) { header.0 != name })])
}

/// The variables a stdio server is given: its configured ones, resolved,
/// then its saved ones.
fn environment(
  raw: Dynamic,
  saved: Dynamic,
) -> Result(List(#(String, String)), String) {
  use raw <- result.try(defined(object(raw)))
  use saved <- result.try(defined(object(saved)))
  use added <- result.try(
    dict.fold(raw, Ok([]), fn(given, target, reference) {
      use given <- result.try(given)
      use value <- result.try(reference_value(reference))
      Ok([#(target, value), ..given])
    }),
  )
  use saved <- result.try(
    dict.fold(saved, Ok([]), fn(given, target, value) {
      use given <- result.try(given)
      use value <- result.try(defined(text(value)))
      use <- bool.guard(
        when: !valid_env_name(target),
        return: Error(invalid_definition),
      )
      Ok([#(target, value), ..given])
    }),
  )
  Ok(list.append(added, saved))
}

/// A literal value, or the value of the daemon variable `{"env": name}`
/// names, which must be set.
fn reference_value(reference: Dynamic) -> Result(String, String) {
  case environment_name(reference) {
    Ok(name) -> required_env(name)
    Error(Nil) -> defined(text(reference))
  }
}

fn environment_name(reference: Dynamic) -> Result(String, Nil) {
  case object(reference) {
    Ok(fields) ->
      case dict.to_list(fields) {
        [#("env", name)] -> text(name)
        _ -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

fn required_env(name: String) -> Result(String, String) {
  variable(name)
  |> result.replace_error("the daemon's environment does not set " <> name)
}

fn valid_env_name(name: String) -> Bool {
  case bit_array.from_string(name) {
    <<first, rest:bytes>> ->
      { letter(first) || first == 0x5F }
      && all_bytes(rest, fn(byte) { alphanumeric(byte) || byte == 0x5F })
    _ -> False
  }
}

/// Whether `value` breaks a line, which a header value cannot.
fn has_newline(value: String) -> Bool {
  string.contains(value, "\n") || string.contains(value, "\r")
}

fn letter(byte: Int) -> Bool {
  byte >= 0x41 && byte <= 0x5A || byte >= 0x61 && byte <= 0x7A
}

fn alphanumeric(byte: Int) -> Bool {
  letter(byte) || byte >= 0x30 && byte <= 0x39
}

fn all_bytes(bytes: BitArray, valid: fn(Int) -> Bool) -> Bool {
  case bytes {
    <<byte, rest:bytes>> -> valid(byte) && all_bytes(rest, valid)
    _ -> True
  }
}

fn check(condition: Bool, next: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  use <- bool.guard(when: !condition, return: Error(Nil))
  next()
}

fn object(value: Dynamic) -> Result(Dict(String, Dynamic), Nil) {
  decode.run(value, decode.dict(decode.string, decode.dynamic))
  |> result.replace_error(Nil)
}

fn native_map() -> decode.Decoder(Dict(Dynamic, Dynamic)) {
  decode.dict(decode.dynamic, decode.dynamic)
}

fn from_map(fields: Dict(Dynamic, Dynamic)) -> Dynamic {
  fields |> dict.to_list |> dynamic.properties
}

fn text(value: Dynamic) -> Result(String, Nil) {
  decode.run(value, decode.string) |> result.replace_error(Nil)
}

fn strings(value: Dynamic) -> Result(List(String), Nil) {
  decode.run(value, decode.list(decode.string)) |> result.replace_error(Nil)
}

/// A map member, or `default` when the value is a map without it.
fn member(value: Dynamic, key: String, default: Dynamic) -> Dynamic {
  decode.run(value, decode.at([key], decode.dynamic)) |> result.unwrap(default)
}

/// The daemon's value of variable `name`, when it is set.
fn variable(name: String) -> Result(String, Nil) {
  albedo_env.lookup(name) |> option.to_result(Nil)
}

fn stdio_environment(
  given: List(#(String, String)),
  keep: List(String),
) -> client.Environment {
  subprocess.exact_environment(given, keep)
}

/// An absolute path to an executable file as given, else the command found
/// on PATH.
fn executable(command: String) -> Result(String, String) {
  case string.starts_with(command, "/"), string.contains(command, "/") {
    True, _ -> runnable(command)
    False, True ->
      subprocess.on_path(command)
      |> result.replace_error("the command " <> command <> " was not found")
    False, False ->
      subprocess.on_path(command)
      |> result.replace_error(
        "the command " <> command <> " is not on the daemon's PATH",
      )
  }
}

fn runnable(path: String) -> Result(String, String) {
  case file_info.read(path) {
    // Without any execute bit no one can run it; which bit applies to the
    // daemon's user is left to the launcher.
    Ok(file_info.Info(kind: file_info.Regular, mode:, ..)) ->
      case int.bitwise_and(mode, 0o111) {
        0 -> Error("the command " <> path <> " is not executable")
        _ -> Ok(path)
      }
    _ -> Error(path <> " is not a file")
  }
}

/// The Python script a stdio server is launched through.
fn launcher() -> Result(String, Nil) {
  use dir <- result.map(priv.directory())
  albedo_file.join(
    albedo_file.join(dir, "python"),
    "runtime/services/mcp_stdio.py",
  )
}

/// The configured servers in name order, and the retry interval, from the
/// `mcp` section as JSON.
pub fn configured_candidates(
  config: String,
) -> Result(#(List(#(String, Dynamic)), Int), Nil) {
  let decoder = {
    use servers <- decode.optional_field(
      "servers",
      dict.new(),
      decode.dict(decode.string, decode.dynamic),
    )
    use retry <- decode.optional_field(
      "retryMs",
      dynamic.int(default_retry_ms),
      decode.dynamic,
    )
    decode.success(#(servers, retry))
  }
  use #(servers, retry) <- result.try(
    json.parse(config, decoder) |> result.replace_error(Nil),
  )
  use retry <- result.try(positive_ms(retry))
  let candidates =
    dict.to_list(servers)
    |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
  Ok(#(candidates, retry))
}

/// An editor's servers with literal credentials in the secrets record.
pub fn overlay_candidates(
  servers: String,
  workspace: String,
) -> Result(List(#(String, Dynamic, Dynamic)), Nil) {
  let variable = {
    use name <- decode.field("name", decode.string)
    use value <- decode.field("value", decode.string)
    decode.success(#(name, value))
  }
  let stdio = {
    use command <- decode.field("command", decode.string)
    use arguments <- decode.field("args", decode.list(decode.dynamic))
    use environment <- decode.field("env", decode.list(variable))
    let config =
      properties([
        #("type", dynamic.string("stdio")),
        #("command", dynamic.string(command)),
        #("args", dynamic.list(arguments)),
        #("cwd", dynamic.string(workspace)),
      ])
    decode.success(#(config, properties([#("env", literals(environment))])))
  }
  let http = {
    use url <- decode.field("url", decode.string)
    use headers <- decode.field("headers", decode.list(variable))
    let config =
      properties([
        #("type", dynamic.string("editor_http")),
        #("url", dynamic.string(url)),
        #("workspace", dynamic.string(workspace)),
      ])
    let normalized =
      list.map(headers, fn(header) { #(string.lowercase(header.0), header.1) })
    let candidate = #(config, properties([#("headers", literals(normalized))]))
    case url_allowed(url) && list.all(headers, valid_editor_header) {
      True -> decode.success(candidate)
      False -> decode.failure(candidate, "editor MCP HTTP configuration")
    }
  }
  let candidate = {
    use name <- decode.field("name", decode.string)
    use #(config, secrets) <- decode.then(decode.one_of(stdio, or: [http]))
    decode.success(#(name, config, secrets))
  }
  json.parse(servers, decode.list(candidate)) |> result.replace_error(Nil)
}

fn literals(pairs: List(#(String, String))) -> Dynamic {
  pairs
  |> list.map(fn(pair) { #(pair.0, dynamic.string(pair.1)) })
  |> properties
}

fn properties(pairs: List(#(String, Dynamic))) -> Dynamic {
  pairs
  |> list.map(fn(pair) { #(dynamic.string(pair.0), pair.1) })
  |> dict.from_list
  |> dict.to_list
  |> dynamic.properties
}

fn valid_editor_header(header: #(String, String)) -> Bool {
  let #(name, value) = header
  let lower = string.lowercase(name)
  albedo_http.is_field_name(name)
  && !list.contains(
    [
      "accept", "connection", "content-length", "content-type", "expect", "host",
      "keep-alive", "last-event-id", "proxy-authorization", "proxy-connection",
      "te", "trailer", "transfer-encoding", "upgrade",
    ],
    lower,
  )
  && !string.starts_with(lower, "mcp-")
  && all_bytes(bit_array.from_string(value), fn(byte) {
    byte == 9 || byte >= 32 && byte != 127
  })
}

/// An editor's servers as the JSON `overlay_candidates` reads.
pub fn encode_editor(servers: List(editor_mcp.McpServer)) -> String {
  json.array(servers, fn(server) {
    let fields = case server {
      editor_mcp.McpServer(_, command, args, env) -> [
        #("command", json.string(command)),
        #("args", json.array(args, json.string)),
        #(
          "env",
          json.array(env, fn(pair) { encode_pair(pair.name, pair.value) }),
        ),
      ]
      editor_mcp.HttpServer(_, url, headers) -> [
        #("url", json.string(url)),
        #(
          "headers",
          json.array(headers, fn(pair) { encode_pair(pair.name, pair.value) }),
        ),
      ]
    }
    json.object([#("name", json.string(server.name)), ..fields])
  })
  |> json.to_string
}

fn encode_pair(name: String, value: String) -> json.Json {
  json.object([#("name", json.string(name)), #("value", json.string(value))])
}
