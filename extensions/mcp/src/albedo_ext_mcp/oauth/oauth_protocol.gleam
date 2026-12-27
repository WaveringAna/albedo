//// OAuth wire protocol helpers for streamable HTTP MCP servers: token
//// endpoint requests, response decoding, JWT account labels, WWW-Authenticate
//// Bearer challenge parsing, RFC 8707/9728 URL canonicalization and
//// validation, and JSON object helpers.

import albedo_bytes/scalars
import albedo_bytes/term
import albedo_clock
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/oauth/oauth_targets as targets
import albedo_http
import albedo_http/buffered
import albedo_model as types
import albedo_protect
import albedo_sdk/network_context
import albedo_sdk/oauth
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/regexp
import gleam/result
import gleam/string
import gleam/uri

const fetch_ms = 15_000

const max_body = 1_048_576

/// The longest URL a server may have a sign-in record keep.
pub const max_url_bytes = 2048

/// The longest token or granted scope, and the longest client id, secret or
/// authentication method, a server's answer may have a sign-in record keep,
/// so one server cannot fill the creds.json document every credential
/// shares. Large enterprise JWTs stay well under them.
const max_token_bytes = 65_536

pub const max_client_bytes = 4096

/// A sign-in record, a token response, or a metadata document.
pub type Object =
  Dict(String, Dynamic)

/// Why a step stopped: a reason the user sees, or a value albedo could not
/// use, which each entrypoint reports in its own words.
pub type Failure {
  Failed(String)
  Broken
}

pub type TokenAnswer {
  Tokens(Object)
  /// The authorization server says the grant is gone, or issued a token
  /// albedo cannot use.
  Refused(String)
  /// The authorization server no longer knows the client
  /// (`invalid_client`), so its registration is gone too.
  Unregistered(String)
  /// The authorization server could not be asked.
  Unasked(String)
  /// The saved client metadata names no usable token endpoint or client
  /// ID, so no refresh can ever be asked.
  MetadataInvalid(String)
}

/// The scope the next sign-in asks for: a pending step-up, else the scopes a
/// 401 challenge named together with those granted before. The challenge's
/// scopes are authoritative (2026-07-28 basic/authorization, "Scope Selection
/// Strategy").
pub fn requested(saved: Object) -> Option(String) {
  case
    text(saved, "stepUp"),
    text(saved, "scope"),
    text(saved, "challengeScope")
  {
    Some(wider), _, _ -> Some(wider)
    None, None, None -> None
    None, granted, challenge -> Some(union(granted, challenge))
  }
}

/// How many scope tokens albedo keeps of what a server names, and how long
/// one may be.
const max_scopes = 64

const max_scope_bytes = 256

/// The RFC 6750 scope tokens in `value` (section 3, `scope-token = 1*( %x21
/// / %x23-5B / %x5D-7E )`), at most `max_scopes` of at most
/// `max_scope_bytes`. Any other word is left out.
pub fn scope_tokens(value: String) -> List(String) {
  lexemes(value)
  |> list.filter(fn(word) {
    list.all(string.to_utf_codepoints(word), scope_character)
    && string.code_unit_size(word) <= max_scope_bytes
  })
  |> list.take(max_scopes)
}

fn scope_character(point: UtfCodepoint) -> Bool {
  let code = string.utf_codepoint_to_int(point)
  code == 0x21
  || { code >= 0x23 && code <= 0x5B }
  || { code >= 0x5D && code <= 0x7E }
}

/// The words of `first` then those of `second` it lacks.
pub fn union(first: Option(String), second: Option(String)) -> String {
  case first, second {
    None, None -> ""
    Some(first), None -> first
    None, Some(second) -> second
    Some(first), Some(second) -> {
      let words = lexemes(first)
      list.append(
        words,
        list.filter(lexemes(second), fn(word) { !list.contains(words, word) }),
      )
      |> string.join(" ")
    }
  }
}

fn lexemes(value: String) -> List(String) {
  string.split(value, " ") |> list.filter(fn(word) { word != "" })
}

/// The `Bearer` parameters of a WWW-Authenticate value (RFC 6750 section 3,
/// RFC 9728 section 5.1), lower-cased names to unquoted values.
pub fn parse_challenge(header: String) -> Dict(String, String) {
  let bearer = case
    regexp.compile(
      "\\bbearer\\b(.*)",
      regexp.Options(case_insensitive: True, multi_line: False),
    )
  {
    Ok(re) ->
      case regexp.scan(re, header) {
        [regexp.Match(submatches: [Some(rest), ..], ..), ..] -> rest
        _ -> ""
      }
    Error(_) -> ""
  }
  case
    regexp.from_string(
      "([A-Za-z_]+)\\s*=\\s*(?:\"((?:[^\"\\\\]|\\\\.)*)\"|([^,\\s]*))",
    )
  {
    Ok(re) ->
      list.fold(regexp.scan(re, bearer), dict.new(), fn(found, match) {
        case match.submatches {
          [Some(key), Some(quoted), ..] ->
            dict.insert(found, string.lowercase(key), unescape(quoted, ""))
          [Some(key), None, Some(token), ..] ->
            dict.insert(found, string.lowercase(key), token)
          [Some(key), ..] -> dict.insert(found, string.lowercase(key), "")
          _ -> found
        }
      })
    Error(_) -> dict.new()
  }
}

/// Each backslash-escaped character as itself.
fn unescape(rest: String, done: String) -> String {
  case string.split_once(rest, "\\") {
    Error(Nil) -> done <> rest
    Ok(#(before, after)) ->
      case string.pop_grapheme(after) {
        Ok(#(escaped, after)) -> unescape(after, done <> before <> escaped)
        Error(Nil) -> done <> before <> "\\"
      }
  }
}

pub fn canonical(url: String) -> Result(String, Nil) {
  case uri.parse(url) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      port: port,
      path: path,
      query: query,
      ..,
    )) -> {
      let query = case query {
        Some(query) -> "?" <> query
        None -> ""
      }
      Ok(
        origin(string.lowercase(scheme), string.lowercase(host), port)
        <> trim_slashes(path)
        <> query,
      )
    }
    _ -> Error(Nil)
  }
}

/// Whether the canonical URL `server` is the canonical `resource` or lies
/// under its path (RFC 9728 section 3.3). A query on `server` is ignored
/// unless `resource` has the same one.
pub fn within(server: String, resource: String) -> Bool {
  let path = case string.split_once(server, "?") {
    Ok(#(path, _)) -> path
    Error(Nil) -> server
  }
  server == resource
  || path == resource
  || string.starts_with(path, resource <> "/")
}

/// Where the server at `url` may publish its protected resource metadata, in
/// the order to ask: the well-known segment put before the path and query
/// (RFC 9728 section 3.1), then before the path alone, then at the root.
pub fn resource_metadata_locations(url: String) -> Result(List(String), Nil) {
  use #(origin, path, parsed) <- result.map(located(url))
  let root = origin <> "/.well-known/oauth-protected-resource"
  let with_query = case parsed.query {
    Some(query) -> [root <> path <> "?" <> query]
    None -> []
  }
  list.unique(list.flatten([with_query, [root <> path, root]]))
}

/// A URL's origin, its path without trailing slashes, and the parsed URL.
pub fn located(url: String) -> Result(#(String, String, uri.Uri), Nil) {
  case uri.parse(url) {
    Ok(
      uri.Uri(scheme: Some(scheme), host: Some(host), port: port, path:, ..) as parsed,
    ) -> Ok(#(origin(scheme, host, port), trim_slashes(path), parsed))
    _ -> Error(Nil)
  }
}

fn trim_slashes(path: String) -> String {
  let bytes = bit_array.from_string(path)
  let size = bit_array.byte_size(bytes)
  case bit_array.slice(bytes, size - 1, 1) {
    Ok(<<"/">>) ->
      bit_array.slice(bytes, 0, size - 1)
      |> result.try(bit_array.to_string)
      |> result.unwrap("")
      |> trim_slashes
    _ -> path
  }
}

fn origin(scheme: String, host: String, port: Option(Int)) -> String {
  let host = case string.contains(host, ":") {
    True -> "[" <> host <> "]"
    False -> host
  }
  case port {
    None -> scheme <> "://" <> host
    Some(port) -> scheme <> "://" <> host <> ":" <> int.to_string(port)
  }
}

/// Why albedo neither opens nor signs in to a server URL `url_allowed`
/// refuses.
pub const url_refusal =
  "the MCP server's URL must be an http or https URL with a host, without user information or a fragment, and without a path that leaves itself: a . or .. segment, an encoded dot, slash, backslash or percent, or a backslash"

/// Whether `url` is an http or https URL with a host, with neither user
/// information nor a fragment, and with no path a server or a proxy in front
/// of it could resolve to one outside the one `within` compares: no `.` or
/// `..` segment, also before a `;` parameter (`..;x`); no percent-encoded
/// dot, slash or backslash; no backslash; and no encoded percent (`%25`),
/// which a second decoding turns into any of those.
pub fn url_allowed(url: String) -> Bool {
  plain_url(url)
  && case uri.parse(url) {
    Ok(uri.Uri(path:, ..)) -> !traversing(path)
    Error(Nil) -> False
  }
}

/// Whether `url` is an http or https URL with a host, with neither user
/// information nor a fragment: the rule a saved server URL kept before its
/// path was checked too, so a saved server albedo now refuses to open can
/// still be listed, disabled, signed out and removed.
pub fn plain_url(url: String) -> Bool {
  case uri.parse(url) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      userinfo: None,
      fragment: None,
      ..,
    )) ->
      host != ""
      && {
        let scheme = string.lowercase(scheme)
        let url = string.lowercase(url)
        scheme == "https"
        && string.starts_with(url, "https:")
        || scheme == "http"
        && string.starts_with(url, "http:")
      }
    _ -> False
  }
}

/// Whether `path` holds a way to step outside itself.
fn traversing(path: String) -> Bool {
  let lowered = string.lowercase(path)
  list.any(["%2e", "%2f", "%5c", "%25", "\\"], string.contains(lowered, _))
  || list.any(string.split(path, "/"), fn(segment) {
    let segment = case string.split_once(segment, ";") {
      Ok(#(before, _)) -> before
      Error(Nil) -> segment
    }
    segment == "." || segment == ".."
  })
}

/// A credential with the token response folded in: the access token, a new
/// refresh token or the old one, when it expires, the granted scope, and the
/// account a token names, for "signed in as".
pub fn with_tokens(
  saved: Object,
  tokens: Object,
  requested: Dynamic,
) -> Object {
  let expires = case decode_field(tokens, "expires_in", decode.int) {
    Ok(seconds) if seconds > 0 ->
      dynamic.int(albedo_clock.system_ms() + seconds * 1000)
    _ -> term.json_null()
  }
  let refresh = case text(tokens, "refresh_token") {
    Some(refresh) -> dynamic.string(refresh)
    None -> field(saved, "refresh")
  }
  let granted = case text(tokens, "scope") {
    Some(scope) -> dynamic.string(scope)
    None -> requested
  }
  let label =
    account_label(
      tokens,
      field(saved, "label"),
      dict.get(saved, "issuer") |> result.unwrap(dynamic.string("")),
    )
  saved
  |> dict.insert("state", dynamic.string("signed_in"))
  |> dict.insert("access", field(tokens, "access_token"))
  |> dict.insert("refresh", refresh)
  |> dict.insert("expires", expires)
  |> dict.insert("scope", granted)
  |> dict.insert("label", label)
  |> dict.drop(["reason", "stepUp"])
}

fn account_label(
  tokens: Object,
  previous: Dynamic,
  issuer: Dynamic,
) -> Dynamic {
  let named =
    ["id_token", "access_token"]
    |> list.filter_map(fn(key) {
      text(tokens, key) |> option.to_result(Nil) |> result.try(jwt_claims)
    })
    |> list.flat_map(fn(claims) {
      list.filter_map(["email", "preferred_username", "name", "sub"], fn(key) {
        case text(claims, key) {
          Some(value) if value != "" -> Ok(value)
          _ -> Error(Nil)
        }
      })
    })
  case named, decode.run(previous, decode.string) {
    [name, ..], _ -> dynamic.string(scalars.take(name, 256))
    [], Ok(_) -> previous
    [], Error(_) ->
      case decode.run(issuer, decode.string) {
        Ok(issuer_url) ->
          case uri.parse(issuer_url) {
            Ok(uri.Uri(host: Some(host), ..)) -> dynamic.string(host)
            _ -> issuer
          }
        Error(_) -> issuer
      }
  }
}

fn jwt_claims(token: String) -> Result(Object, Nil) {
  case string.split(token, ".") {
    [_, payload, _] -> {
      use bytes <- result.try(bit_array.base64_url_decode(payload))
      json.parse_bits(bytes, object_decoder()) |> result.replace_error(Nil)
    }
    _ -> Error(Nil)
  }
}

/// A token request in the sign-in of `server`.
pub fn token_request(
  server: targets.Server,
  client: Object,
  form: List(#(String, String)),
) -> TokenAnswer {
  case client_metadata(client) {
    Ok(#(endpoint, id)) -> {
      let method =
        dict.get(client, "authMethod") |> result.unwrap(dynamic.string("none"))
      let secret = text(client, "clientSecret")
      let #(form, headers) = case decode.run(method, decode.string), secret {
        Ok("client_secret_basic"), Some(secret) -> {
          let basic =
            bit_array.base64_encode(
              bit_array.from_string(
                oauth.form_component(id) <> ":" <> oauth.form_component(secret),
              ),
              True,
            )
          #(form, [#("authorization", "Basic " <> basic)])
        }
        Ok("client_secret_post"), Some(secret) -> #(
          list.append(form, [#("client_id", id), #("client_secret", secret)]),
          [],
        )
        _, _ -> #(list.append(form, [#("client_id", id)]), [])
      }
      let body =
        buffered.Body(
          "application/x-www-form-urlencoded",
          bit_array.from_string(oauth.form_query(form)),
        )
      let told = fn(status, answer) {
        described("the token request", status, answer)
        |> without(form_secrets(form, secret))
      }
      case fetch_json(server, "post", endpoint, headers, Some(body)) {
        Ok(#(200, Some(answer))) -> decode_token_response(answer, told)
        Ok(#(status, answer)) -> unsuccessful(status, answer, told)
        Error(reason) -> Unasked(reason)
      }
    }
    Error(Nil) -> MetadataInvalid("MCP OAuth client metadata is invalid")
  }
}

/// What a token endpoint's other answers mean (RFC 6749 section 5.2): only
/// `invalid_grant` with a 400, and `invalid_client` with a 400 or a 401, say
/// the grant or the client is gone, so only a new sign-in helps; any other,
/// such as a rate limit or a server error whatever its body says, may pass.
fn unsuccessful(
  status: Int,
  answer: Option(Dynamic),
  told: fn(Int, Option(Dynamic)) -> String,
) -> TokenAnswer {
  let reason = told(status, answer)
  let error =
    option.to_result(answer, Nil)
    |> result.try(fn(answer) {
      decode.run(answer, decode.at(["error"], decode.string))
      |> result.replace_error(Nil)
    })
  case error, status {
    Ok("invalid_grant"), 400 -> Refused(reason)
    Ok("invalid_client"), 400 | Ok("invalid_client"), 401 ->
      Unregistered(reason)
    _, _ -> Unasked(reason)
  }
}

fn decode_token_response(
  answer: Dynamic,
  told: fn(Int, Option(Dynamic)) -> String,
) -> TokenAnswer {
  case decode.run(answer, object_decoder()) {
    Error(_) -> Unasked(told(200, Some(answer)))
    Ok(tokens) ->
      case text(tokens, "access_token"), sendable(tokens), storable(tokens) {
        None, _, _ -> Unasked(told(200, Some(answer)))
        Some(_), True, True -> Tokens(tokens)
        Some(_), False, _ ->
          Refused("the authorization server issued a token albedo cannot send")
        Some(_), True, False ->
          Refused("the authorization server issued a token albedo cannot store")
      }
  }
}

/// The values of a token request an answer must not repeat: its code, code
/// verifier and refresh token, the client's secret, and the resource with
/// each value of its query, which may hold a server's secret.
fn form_secrets(
  form: List(#(String, String)),
  secret: Option(String),
) -> List(String) {
  form
  |> list.flat_map(fn(field) {
    case field.0 {
      "code" | "code_verifier" | "refresh_token" -> [field.1]
      "resource" -> [field.1, ..query_values(field.1)]
      _ -> []
    }
  })
  |> list.append(option.values([secret]))
}

fn query_values(url: String) -> List(String) {
  case uri.parse(url) {
    Ok(uri.Uri(query: Some(query), ..)) ->
      string.split(query, "&")
      |> list.filter_map(fn(parameter) {
        string.split_once(parameter, "=") |> result.map(fn(pair) { pair.1 })
      })
    _ -> []
  }
}

/// `text` on one bounded line without any of `secrets`, whatever their case
/// or percent-encoding (`open_failure.line`).
fn without(text: String, secrets: List(String)) -> String {
  open_failure.line(text, secrets)
}

/// The token endpoint and client ID a token request uses: an http(s) URL
/// with a host, and a nonempty ID. Anything else can never be asked, so it
/// is refused as invalid metadata rather than as a request that failed.
fn client_metadata(client: Object) -> Result(#(String, String), Nil) {
  use endpoint <- result.try(decode_field(
    client,
    "tokenEndpoint",
    decode.string,
  ))
  use id <- result.try(decode_field(client, "clientId", decode.string))
  use <- bool.guard(when: !url_allowed(endpoint), return: Error(Nil))
  case uri.parse(endpoint), id {
    _, "" -> Error(Nil)
    Ok(uri.Uri(scheme: Some(scheme), host: Some(host), ..)), _ if host != "" ->
      case string.lowercase(scheme) {
        "https" | "http" -> Ok(#(endpoint, id))
        _ -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
}

/// Whether every token and the scope a token response gives fit in a
/// sign-in record.
fn storable(tokens: Object) -> Bool {
  list.all(["access_token", "refresh_token", "scope"], fn(key) {
    case text(tokens, key) {
      Some(value) -> string.code_unit_size(value) <= max_token_bytes
      None -> True
    }
  })
}

/// Whether a token response's fields describe a token albedo can send: a
/// bearer token, in any case, or one with no `token_type` at all.
pub fn sendable(tokens: Object) -> Bool {
  token_type(tokens) == Ok("bearer")
}

/// The lowercase token type. Bearer is the default only when the field is
/// absent; a present value that is not a string is an error.
fn token_type(tokens: Object) -> Result(String, Nil) {
  case dict.get(tokens, "token_type") {
    Error(_) -> Ok("bearer")
    Ok(kind) ->
      decode.run(kind, decode.string)
      |> result.map(string.lowercase)
      |> result.replace_error(Nil)
  }
}

/// The most scalars of an OAuth `error` code a reason keeps; real codes are
/// a word or two.
const max_error_code = 64

/// Why a request failed, in the server's words cut to a bound on one line
/// (`open_failure.line`): its OAuth `error` code and description, or the
/// status.
pub fn described(what: String, status: Int, answer: Option(Dynamic)) -> String {
  let error =
    option.to_result(answer, Nil)
    |> result.try(fn(answer) {
      decode.run(answer, object_decoder()) |> result.replace_error(Nil)
    })
  case
    result.try(error, fn(answer) {
      option.to_result(text(answer, "error"), Nil)
    })
  {
    Ok(error_code) -> {
      let detail = case
        result.try(error, fn(answer) {
          option.to_result(text(answer, "error_description"), Nil)
        })
      {
        Ok(detail) -> ": " <> scalars.take(detail, 512)
        Error(Nil) -> ""
      }
      open_failure.line(
        what
          <> " was refused ("
          <> scalars.take(error_code, max_error_code)
          <> detail
          <> ")",
        [],
      )
    }
    Error(Nil) -> what <> " failed with HTTP " <> int.to_string(status)
  }
}

const redirected =
  "the authorization server answered with a redirect, which albedo does not follow"

/// The most redirects a metadata request follows.
const max_redirects = 3

/// The status and decoded JSON body of one request in the sign-in of
/// `server`, None for a body that is not JSON, or why the server could not
/// be asked. Each request has a connection of its own, closed after it, so
/// no answer to one can be read as another's; its body is read up to 1 MiB.
/// A metadata request (a GET) follows at most three redirects, each to an
/// allowed URL the server may name and never from https to http, with no
/// credentials; a registration or token request follows none. A redirect
/// not followed fails with a constant reason, so a metadata location that
/// answers one holds no usable document. Every request goes only where
/// `oauth_targets` admits it. A fault reading the answer is a failed
/// request, never a crash of the caller.
pub fn fetch_json(
  server: targets.Server,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(buffered.Body),
) -> Result(#(Int, Option(Dynamic)), String) {
  let hops = case string.lowercase(method) {
    "get" -> max_redirects
    _ -> 0
  }
  let headers = [#("accept", "application/json"), ..headers]
  albedo_protect.rescue(fn() {
    fetched(server, method, url, headers, body, hops)
  })
  |> result.lazy_unwrap(fn() { Error(unreachable(url)) })
}

fn fetched(
  server: targets.Server,
  method: String,
  url: String,
  headers: List(#(String, String)),
  body: Option(buffered.Body),
  hops: Int,
) -> Result(#(Int, Option(Dynamic)), String) {
  let check = Some(targets.admission(server, url))
  let options =
    albedo_http.Options(
      ..network_context.connection_options(),
      admit: check,
      guard: check,
    )
  case
    buffered.send_fresh(options, method, url, headers, body, fetch_ms, max_body)
  {
    Ok(buffered.Response(status, answer, _)) if status >= 300 && status < 400 ->
      case hops > 0, redirect_target(server, url, answer) {
        True, Ok(next) ->
          fetched(
            server,
            method,
            next,
            credential_free(headers),
            body,
            hops - 1,
          )
        _, _ -> Error(redirected)
      }
    Ok(buffered.Response(status, _, response)) ->
      Ok(#(
        status,
        json.parse_bits(response, decode.dynamic) |> option.from_result,
      ))
    Error(buffered.TooLarge) -> Error("the answer was too large")
    Error(buffered.Stream(albedo_http.RequestRefused(reason))) -> Error(reason)
    Error(_) -> Error(unreachable(url))
  }
}

/// Where a redirect from `url` goes, when a metadata request may follow it:
/// a URL `url_allowed` accepts, that `server` may name, and not from https
/// to http.
fn redirect_target(
  server: targets.Server,
  url: String,
  headers: List(#(String, String)),
) -> Result(String, Nil) {
  use location <- result.try(list.key_find(headers, "location"))
  use base <- result.try(uri.parse(url))
  use target <- result.try(buffered.redirect_target(base, location))
  let target = uri.to_string(target)
  case url_allowed(target) && targets.allowed(server, target) {
    True -> Ok(target)
    False -> Error(Nil)
  }
}

fn credential_free(
  headers: List(#(String, String)),
) -> List(#(String, String)) {
  list.filter(headers, fn(header) {
    !list.contains(["authorization", "cookie"], string.lowercase(header.0))
  })
}

fn unreachable(url: String) -> String {
  let host = case uri.parse(url) {
    Ok(uri.Uri(host: Some(host), ..)) -> host
    _ -> url
  }
  "could not reach " <> host
}

pub fn object_decoder() -> decode.Decoder(Object) {
  decode.dict(decode.string, decode.dynamic)
}

pub fn to_dynamic(value: Object) -> Dynamic {
  value
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

pub fn encode_json(value: Dynamic) -> String {
  types.encode_value(value) |> json.to_string
}

/// A field's value, or null when it is absent.
pub fn field(value: Object, key: String) -> Dynamic {
  dict.get(value, key) |> result.unwrap(term.json_null())
}

pub fn text(value: Object, key: String) -> Option(String) {
  decode_field(value, key, decode.string) |> option.from_result
}

pub fn decode_field(
  value: Object,
  key: String,
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  dict.get(value, key)
  |> result.try(fn(value) {
    decode.run(value, decoder) |> result.replace_error(Nil)
  })
}
