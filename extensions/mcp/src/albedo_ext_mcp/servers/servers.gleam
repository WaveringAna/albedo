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

/// A stdio `env` or HTTP `headers` value: a literal string, or the name of a
/// daemon environment variable that `transport` reads at connect time.
pub type EnvValue {
  Literal(value: String)
  EnvRef(name: String)
}

pub type Transport {
  Stdio(
    command: String,
    arguments: List(String),
    cwd: Option(String),
    environment: Dict(String, EnvValue),
  )
  /// A server at the unix socket `path`, with no program behind it.
  Socket(path: String)
  Http(
    url: String,
    headers: Dict(String, EnvValue),
    bearer_token_env_var: Option(String),
    oauth: Bool,
  )
}

pub type Server {
  Server(
    transport: Transport,
    enabled: Bool,
    enabled_tools: Option(List(String)),
    disabled_tools: List(String),
    channel: Bool,
    startup_timeout_ms: Int,
    call_timeout_ms: Int,
    /// None when the settings name no ceiling, so `servers` applies its
    /// default and a server saved before the setting keeps its fingerprint.
    max_call_timeout_ms: Option(Int),
  )
}

pub type Config {
  Config(servers: Dict(String, Server), retry_ms: Int)
}

/// Decodes one configured server from the `mcp.servers` settings map.
pub fn server_decoder() -> decode.Decoder(Server) {
  use kind <- decode.field("type", decode.string)
  use enabled <- decode.optional_field("enabled", True, decode.bool)
  use enabled_tools <- decode.optional_field(
    "enabledTools",
    None,
    decode.optional(decode.list(decode.string)),
  )
  use disabled_tools <- decode.optional_field(
    "disabledTools",
    [],
    decode.list(decode.string),
  )
  use channel <- decode.optional_field("channel", False, decode.bool)
  use startup <- decode.optional_field(
    "startupTimeoutMs",
    default_startup_ms,
    positive_ms_decoder(),
  )
  use call <- decode.optional_field(
    "callTimeoutMs",
    default_call_ms,
    positive_ms_decoder(),
  )
  use max_call <- decode.optional_field(
    "maxCallTimeoutMs",
    None,
    decode.optional(positive_ms_decoder()),
  )
  let transport_decoder = case kind {
    "stdio" -> {
      use command <- decode.field("command", decode.string)
      use arguments <- decode.optional_field(
        "args",
        [],
        decode.list(decode.string),
      )
      use cwd <- decode.optional_field(
        "cwd",
        None,
        decode.optional(decode.string),
      )
      use environment <- decode.optional_field(
        "env",
        dict.new(),
        decode.dict(decode.string, saved_env_value_decoder()),
      )
      decode.success(Stdio(command, arguments, cwd, environment))
    }
    "socket" -> {
      use path <- decode.field("socket", decode.string)
      decode.success(Socket(path))
    }
    "http" -> {
      use url <- decode.field("url", decode.string)
      use headers <- decode.optional_field(
        "headers",
        dict.new(),
        decode.dict(decode.string, saved_env_value_decoder()),
      )
      use bearer <- decode.optional_field(
        "bearerTokenEnvVar",
        None,
        decode.optional(decode.string),
      )
      use oauth <- decode.optional_field("oauth", True, decode.bool)
      decode.success(Http(url, headers, bearer, oauth))
    }
    _ -> decode.failure(Stdio("", [], None, dict.new()), "MCP transport type")
  }
  use transport <- decode.then(transport_decoder)
  let server =
    Server(
      transport,
      enabled,
      enabled_tools,
      disabled_tools,
      channel,
      startup,
      call,
      max_call,
    )
  case option.unwrap(max_call, call) >= call {
    True -> decode.success(server)
    False -> decode.failure(server, "positive MCP timeouts")
  }
}

/// Converts a typed configured server to the Dynamic map shape that
/// `fingerprint`, `transport`, `timeouts`, and `catalogue` expect, matching
/// the JSON field layout and optional-key omission so saved fingerprints stay
/// stable.
pub fn to_dynamic(server: Server) -> Dynamic {
  let common = [
    #("enabled", dynamic.bool(server.enabled)),
    #(
      "disabledTools",
      dynamic.list(list.map(server.disabled_tools, dynamic.string)),
    ),
    #("channel", dynamic.bool(server.channel)),
    #("startupTimeoutMs", dynamic.int(server.startup_timeout_ms)),
    #("callTimeoutMs", dynamic.int(server.call_timeout_ms)),
  ]
  let common = case server.enabled_tools {
    None -> common
    Some(values) -> [
      #("enabledTools", dynamic.list(list.map(values, dynamic.string))),
      ..common
    ]
  }
  let common = case server.max_call_timeout_ms {
    None -> common
    Some(ms) -> [#("maxCallTimeoutMs", dynamic.int(ms)), ..common]
  }
  let encode_env = fn(values: Dict(String, EnvValue)) {
    dict.to_list(values)
    |> list.map(fn(entry) {
      #(entry.0, case entry.1 {
        Literal(value) -> dynamic.string(value)
        EnvRef(name) -> properties([#("env", dynamic.string(name))])
      })
    })
    |> properties
  }
  let nullable = fn(value) {
    case value {
      Some(text) -> dynamic.string(text)
      None -> term.json_null()
    }
  }
  case server.transport {
    Stdio(command, arguments, cwd, environment) -> [
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string(command)),
      #("args", dynamic.list(list.map(arguments, dynamic.string))),
      #("cwd", nullable(cwd)),
      #("env", encode_env(environment)),
      ..common
    ]
    Socket(path) -> [
      #("type", dynamic.string("socket")),
      #("socket", dynamic.string(path)),
      ..common
    ]
    Http(url, headers, bearer, oauth) -> [
      #("type", dynamic.string("http")),
      #("url", dynamic.string(url)),
      #("headers", encode_env(headers)),
      #("bearerTokenEnvVar", nullable(bearer)),
      #("oauth", dynamic.bool(oauth)),
      ..common
    ]
  }
  |> properties
}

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
fn positive_ms_decoder() -> decode.Decoder(Int) {
  use ms <- decode.then(decode.int)
  case ms > 0 && ms <= 3_600_000 {
    True -> decode.success(ms)
    False -> decode.failure(ms, "positive milliseconds")
  }
}

/// The startup and call timeouts of a server's configuration.
pub fn timeouts(config: Dynamic) -> Result(#(Int, Int), Nil) {
  let decoder = {
    use startup <- decode.optional_field(
      "startupTimeoutMs",
      default_startup_ms,
      positive_ms_decoder(),
    )
    use call <- decode.optional_field(
      "callTimeoutMs",
      default_call_ms,
      positive_ms_decoder(),
    )
    decode.success(#(startup, call))
  }
  decode.run(config, decoder) |> result.replace_error(Nil)
}

/// The longest a call to a server may run while it reports progress: its
/// `maxCallTimeoutMs`, or the default when the settings name none.
pub fn call_ceiling(config: Dynamic) -> Int {
  decode.run(config, decode.at(["maxCallTimeoutMs"], positive_ms_decoder()))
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
  let any_map = decode.dict(decode.dynamic, decode.dynamic)
  use config <- result.try(
    decode.run(config, any_map)
    |> result.replace_error("MCP server entry must be an object"),
  )
  use secrets <- result.try(
    decode.run(secrets, any_map)
    |> result.replace_error("MCP server entry must be an object"),
  )
  let server =
    config
    |> dict.delete(dynamic.string("tools"))
    |> dict.delete(dynamic.string("channel"))
    |> dict.delete(dynamic.string("protocolVersion"))
    |> term.to_dynamic
  let stable =
    dict.delete(secrets, dynamic.string("oauth"))
    |> without_binding
    |> term.to_dynamic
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
  case
    dict.get(secrets, key)
    |> result.try(fn(value) {
      decode.run(value, decode.dict(decode.dynamic, decode.dynamic))
      |> result.replace_error(Nil)
    })
  {
    Ok(client) ->
      case dict.has_key(client, issuer) {
        True ->
          dict.insert(
            secrets,
            key,
            term.to_dynamic(dict.delete(client, issuer)),
          )
        False -> secrets
      }
    Error(Nil) -> secrets
  }
}

/// Checks saved transport references and a secrets patch without resolving
/// environment variables or starting a client.
pub fn validate_settings(
  name: String,
  server: Option(Dynamic),
  secret: Dynamic,
) -> Result(Nil, String) {
  {
    use <- bool.guard(when: !valid_name(name), return: Error(Nil))
    use _ <- result.try(case server {
      None -> Ok(Nil)
      Some(config) ->
        decode.run(config, validate_server_decoder())
        |> result.replace_error(Nil)
    })
    use secret <- result.try(
      decode.run(secret, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Nil),
    )
    dict.to_list(secret)
    |> list.try_each(fn(entry) { validate_secret(entry.0, entry.1) })
  }
  |> result.replace_error(invalid_settings)
}

fn validate_server_decoder() -> decode.Decoder(Nil) {
  use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
  use server <- decode.then(server_decoder())
  use oauth <- decode.optional_field("oauth", True, decode.bool)
  use _ <- decode.optional_field("args", [], decode.list(decode.string))
  use pin <- decode.optional_field(
    "protocolVersion",
    None,
    decode.optional(decode.string),
  )
  use bearer <- decode.optional_field(
    "bearerTokenEnvVar",
    None,
    decode.optional(decode.string),
  )
  use headers <- decode.optional_field(
    "headers",
    dict.new(),
    decode.dict(decode.string, env_value_decoder()),
  )
  use env <- decode.optional_field(
    "env",
    dict.new(),
    decode.dict(decode.string, env_value_decoder()),
  )
  let valid =
    valid_transport(fields, server.transport, oauth, pin)
    && option.map(pin, list.contains(oauth_discovery.origin_sign_in_versions, _))
    != Some(False)
    && option.map(bearer, valid_env_name) != Some(False)
    && valid_references("headers", headers)
    && valid_references("env", env)
  case valid {
    True -> decode.success(Nil)
    False -> decode.failure(Nil, "valid MCP server")
  }
}

fn valid_transport(
  fields: Dict(String, Dynamic),
  transport: Transport,
  oauth: Bool,
  pin: Option(String),
) -> Bool {
  case transport {
    Http(url:, ..) ->
      { oauth || pin == None }
      && oauth.plain_url(url)
      && unreferenced(fields, ["command", "socket"])
    Stdio(command:, ..) ->
      valid_local_transport(fields, oauth, pin, command != "", ["url", "socket"])
    Socket(path:) ->
      valid_local_transport(fields, oauth, pin, socket_allowed(path), [
        "command",
        "url",
      ])
  }
}

fn valid_local_transport(
  fields: Dict(String, Dynamic),
  oauth: Bool,
  pin: Option(String),
  target_ok: Bool,
  others: List(String),
) -> Bool {
  oauth && pin == None && target_ok && unreferenced(fields, others)
}

fn valid_references(field: String, references: Dict(String, EnvValue)) -> Bool {
  dict.to_list(references)
  |> list.all(fn(entry) {
    let #(target, reference) = entry
    valid_target(field, target)
    && case reference {
      EnvRef(name) -> valid_env_name(name)
      Literal(literal) -> field != "headers" || !has_newline(literal)
    }
  })
}

/// A configured client: a text id, and an issuer, when saved, that is an
/// http(s) URL with a host.
fn validate_client_decoder() -> decode.Decoder(Nil) {
  use _ <- decode.then(decode.dict(decode.string, decode.dynamic))
  use id <- decode.field("clientId", decode.string)
  use issuer <- decode.optional_field(
    "issuer",
    None,
    decode.map(decode.string, Some),
  )
  let valid_issuer = case issuer {
    None -> True
    Some(url) -> oauth.plain_url(url)
  }
  case id != "" && valid_issuer {
    True -> decode.success(Nil)
    False -> decode.failure(Nil, "valid OAuth client")
  }
}

fn validate_secret(field: String, value: Dynamic) -> Result(Nil, Nil) {
  case field {
    "bearerToken" -> {
      use token <- result.try(
        decode.run(value, decode.optional(decode.string))
        |> result.replace_error(Nil),
      )
      case token {
        Some(token) ->
          bool.guard(has_newline(token), Error(Nil), fn() { Ok(Nil) })
        None -> Ok(Nil)
      }
    }
    "oauth" ->
      decode.run(value, decode.dict(decode.string, decode.dynamic))
      |> result.replace(Nil)
      |> result.replace_error(Nil)
    "oauthClient" ->
      decode.run(value, validate_client_decoder()) |> result.replace_error(Nil)
    "headers" | "env" -> validate_secret_entries(field, value)
    _ -> Error(Nil)
  }
}

fn validate_secret_entries(field: String, value: Dynamic) -> Result(Nil, Nil) {
  let entries_decoder =
    decode.optional(decode.dict(decode.string, decode.optional(decode.string)))
  use entries <- result.try(
    decode.run(value, entries_decoder) |> result.replace_error(Nil),
  )
  let changes = option.unwrap(entries, dict.new())
  let valid =
    dict.to_list(changes)
    |> list.all(fn(entry) {
      valid_target(field, entry.0)
      && option.map(entry.1, fn(lit) { field != "headers" || !has_newline(lit) })
      != Some(False)
    })
  bool.guard(!valid, Error(Nil), fn() { Ok(Nil) })
}

/// A server entry names exactly one transport, so the references of another
/// one are refused.
fn unreferenced(fields: Dict(String, Dynamic), others: List(String)) -> Bool {
  !list.any(others, fn(key) {
    case dict.get(fields, key) {
      Ok(value) -> value != term.json_null()
      Error(Nil) -> False
    }
  })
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
  let sent = sent(config, secrets)
  case decode.run(config, decode.at(["type"], decode.string)) {
    Ok("http") -> http_transport(name, False, config, secrets, sent, auths)
    Ok("editor_http") ->
      http_transport(name, True, config, secrets, sent, auths)
    Ok("stdio") -> stdio_transport(config, secrets)
    Ok("socket") -> socket_transport(config)
    _ -> Error(invalid_definition)
  }
}

/// What a server is sent that an error must not repeat: its header values,
/// with the credential after the scheme of one like `Bearer <token>`, its
/// environment values, and the query values of its URL as written and
/// decoded.
pub fn sent(config: Dynamic, secrets: Dynamic) -> List(String) {
  let headers =
    http_headers(config, secrets)
    |> result.unwrap([])
    |> list.flat_map(fn(header) { [header.1, ..credential(header.1)] })
  let environment =
    environment(config, secrets)
    |> result.unwrap([])
    |> list.map(fn(variable) { variable.1 })
  let query =
    decode.run(config, decode.at(["url"], decode.string))
    |> result.replace_error(Nil)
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

fn http_transport(
  name: String,
  editor: Bool,
  config: Dynamic,
  secrets: Dynamic,
  sent: List(String),
  auths: Auths,
) -> Result(client.Transport, String) {
  use url <- result.try(
    decode.run(config, decode.at(["url"], decode.string))
    |> result.replace_error(invalid_definition),
  )
  use <- bool.guard(when: url == "", return: Error(invalid_definition))
  use <- bool.guard(when: !url_allowed(url), return: Error(oauth.url_refusal))
  use headers <- result.try(http_headers(config, secrets))
  let authorised =
    list.any(headers, fn(header) {
      string.lowercase(header.0) == "authorization"
    })
  let oauth_off =
    decode.run(config, decode.at(["oauth"], decode.bool)) == Ok(False)
  let workspace =
    decode.run(config, decode.at(["workspace"], decode.string))
    |> result.unwrap("")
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
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use url <- decode.field("url", decode.string)
    case kind {
      "editor_http" -> decode.success(url)
      _ -> decode.failure(url, "editor_http")
    }
  }
  use url <- result.map(
    decode.run(config, decoder) |> result.replace_error(Nil),
  )
  let authorised =
    decode.run(
      secrets,
      decode.at(["headers"], decode.dict(decode.string, decode.dynamic)),
    )
    |> result.map(dict.has_key(_, "authorization"))
    |> result.unwrap(False)
  #(url, authorised)
}

fn stdio_transport(
  config: Dynamic,
  secrets: Dynamic,
) -> Result(client.Transport, String) {
  let decoder = {
    use command <- decode.field("command", decode.string)
    use arguments <- decode.optional_field(
      "args",
      [],
      decode.list(decode.string),
    )
    use cwd <- decode.optional_field(
      "cwd",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(command, arguments, option.unwrap(cwd, "")))
  }
  use #(command, arguments, cwd) <- result.try(
    decode.run(config, decoder) |> result.replace_error(invalid_definition),
  )
  use <- bool.guard(when: command == "", return: Error(invalid_definition))
  use given <- result.try(environment(config, secrets))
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

fn socket_transport(config: Dynamic) -> Result(client.Transport, String) {
  use path <- result.try(
    decode.run(config, decode.at(["socket"], decode.string))
    |> result.replace_error(invalid_definition),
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
  config: Dynamic,
  secrets: Dynamic,
) -> Result(List(#(String, String)), String) {
  let config_decoder = {
    use headers <- decode.optional_field(
      "headers",
      dict.new(),
      decode.dict(decode.string, env_value_decoder()),
    )
    use variable <- decode.optional_field(
      "bearerTokenEnvVar",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(headers, variable))
  }
  let secrets_decoder = {
    use saved <- decode.optional_field(
      "headers",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    use token <- decode.optional_field(
      "bearerToken",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(saved, token))
  }
  use #(raw, variable) <- result.try(
    decode.run(config, config_decoder)
    |> result.replace_error(invalid_definition),
  )
  use resolved <- result.try(
    dict.fold(raw, Ok([]), fn(headers, name, reference) {
      use headers <- result.try(headers)
      use value <- result.try(resolve_env_value(reference))
      set_header(headers, name, value)
    }),
  )
  use #(saved, token) <- result.try(
    decode.run(secrets, secrets_decoder)
    |> result.replace_error(invalid_definition),
  )
  use headers <- result.try(
    dict.fold(saved, Ok(resolved), fn(headers, name, value) {
      use headers <- result.try(headers)
      set_header(headers, name, value)
    }),
  )
  case variable, token {
    None, None -> Ok(headers)
    Some(variable), None -> {
      use token <- result.try(required_env(variable))
      set_header(headers, "authorization", "Bearer " <> token)
    }
    None, Some(token) if token != "" ->
      set_header(headers, "authorization", "Bearer " <> token)
    _, _ -> Error(invalid_definition)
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
  config: Dynamic,
  secrets: Dynamic,
) -> Result(List(#(String, String)), String) {
  use raw <- result.try(
    decode.run(
      config,
      decode.optional_field(
        "env",
        dict.new(),
        decode.dict(decode.string, env_value_decoder()),
        decode.success,
      ),
    )
    |> result.replace_error(invalid_definition),
  )
  use saved <- result.try(
    decode.run(
      secrets,
      decode.optional_field(
        "env",
        dict.new(),
        decode.dict(decode.string, decode.string),
        decode.success,
      ),
    )
    |> result.replace_error(invalid_definition),
  )
  use added <- result.try(
    dict.fold(raw, Ok([]), fn(given, target, reference) {
      use given <- result.try(given)
      use value <- result.try(resolve_env_value(reference))
      Ok([#(target, value), ..given])
    }),
  )
  use saved <- result.try(
    dict.fold(saved, Ok([]), fn(given, target, value) {
      use given <- result.try(given)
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
fn resolve_env_value(reference: EnvValue) -> Result(String, String) {
  case reference {
    EnvRef(name) -> required_env(name)
    Literal(value) -> Ok(value)
  }
}

/// Lenient env/header value decoder for reading already-saved settings:
/// accepts an `{"env": name}` object even if extra keys were saved earlier.
fn saved_env_value_decoder() -> decode.Decoder(EnvValue) {
  decode.one_of(decode.map(decode.string, Literal), [
    decode.map(decode.field("env", decode.string, decode.success), EnvRef),
  ])
}

/// Strict env/header value decoder for settings validation and transport
/// resolution: an env reference must contain only the `"env"` key.
fn env_value_decoder() -> decode.Decoder(EnvValue) {
  let reference = {
    use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
    case dict.to_list(fields) {
      [#("env", value)] ->
        case decode.run(value, decode.string) {
          Ok(name) -> decode.success(EnvRef(name))
          Error(_) -> decode.failure(EnvRef(""), "env name")
        }
      _ -> decode.failure(EnvRef(""), "env reference")
    }
  }
  decode.one_of(decode.map(decode.string, Literal), [reference])
}

fn required_env(name: String) -> Result(String, String) {
  albedo_env.lookup(name)
  |> option.to_result("the daemon's environment does not set " <> name)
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
