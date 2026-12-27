//// Where an MCP server's OAuth sign-in goes: its protected resource
//// metadata (RFC 9728), then the authorization server it names and that
//// server's metadata (RFC 8414 and OpenID Connect discovery, in the spec's
//// order). A server that publishes no resource metadata, as a 2025-03-26
//// server does not, signs in at its own origin (2025-03-26
//// basic/authorization): through the metadata there, else the default
//// endpoints. Only a server whose settings pin 2025-03-26 is signed in
//// there; the version a server opens a connection with is its own claim, so
//// it cannot open that path, and any other server needs resource metadata.

import albedo_bytes/term
import albedo_ext_mcp/oauth/oauth_protocol.{
  type Failure, type Object, Broken, Failed,
} as protocol
import albedo_ext_mcp/oauth/oauth_targets as targets
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// What a server's well-known locations hold.
type Published {
  Found(Object)
  /// Every location answered 404 Not Found.
  Absent
  /// No location held a document albedo can use, and at least one answered
  /// something other than 404: a document that fails its check, a body that
  /// is not a JSON object, another status, or nothing at all.
  Unusable
}

const no_pkce =
  Failed("the authorization server does not support PKCE with S256")

const no_metadata =
  Failed("the authorization server publishes no metadata for its issuer")

const no_resource_metadata =
  Failed(
    "the server publishes no protected resource metadata; an MCP server older than 2025-06-18 needs its protocol version set to 2025-03-26 in its settings",
  )

/// The protocol versions whose servers publish no protected resource
/// metadata and sign in at their own origin (2025-03-26
/// basic/authorization). Only a server whose `protocolVersion` setting pins
/// one of them is signed in that way: the version a server opens with is its
/// own claim, so it cannot open that path.
pub const origin_sign_in_versions = ["2025-03-26", "2024-11-05"]

/// The resource metadata the 401 named, else the well-known locations in the
/// spec's order. None when the server publishes none at the well-known
/// locations, as a 2025-03-26 server does not.
pub fn protected_resource(
  server: targets.Server,
  named: Dynamic,
) -> Result(Option(Object), Failure) {
  use well_known <- result.try(
    protocol.resource_metadata_locations(targets.url(server))
    |> result.replace_error(Broken),
  )
  // RFC 9728 section 2: `resource` is required.
  let names_servers = fn(document) {
    result.is_ok(protocol.decode_field(
      document,
      "authorization_servers",
      decode.list(decode.dynamic),
    ))
    && protocol.text(document, "resource") != None
  }
  let missing = Failed("the server publishes no protected resource metadata")
  case decode.run(named, decode.string) {
    Ok(value) -> {
      use _ <- result.try(allowed_endpoint(server, value))
      first_document(server, [value], names_servers, missing)
      |> result.map(Some)
    }
    Error(_) ->
      case published(server, well_known, names_servers, []) {
        Found(document) -> Ok(Some(document))
        Absent -> Ok(None)
        Unusable -> Error(missing)
      }
  }
}

/// The authorization server a sign-in to `server` goes to and its metadata: the
/// first one `resource` names, or, when it publishes no resource metadata,
/// the server's own origin if its settings pin a version that signs in there.
pub fn authorization_server(
  server: targets.Server,
  resource: Option(Object),
  pinned: Option(String),
) -> Result(#(String, Object), Failure) {
  case resource {
    Some(resource) -> named_authorization_server(server, resource)
    None -> origin_authorization_server(server, pinned)
  }
}

/// The first authorization server the protected resource metadata names,
/// and its metadata.
fn named_authorization_server(
  server: targets.Server,
  resource: Object,
) -> Result(#(String, Object), Failure) {
  let unnamed = Failed("the server names no authorization server")
  use issuer <- result.try(
    case
      protocol.decode_field(
        resource,
        "authorization_servers",
        decode.list(decode.dynamic),
      )
    {
      Ok([first, ..]) ->
        decode.run(first, decode.string) |> result.replace_error(unnamed)
      _ -> Error(unnamed)
    },
  )
  use _ <- result.try(allowed_endpoint(server, issuer))
  // RFC 8414 section 2: an issuer "has no query or fragment components".
  use <- bool.guard(
    when: result.map(uri.parse(issuer), fn(parsed) { parsed.query }) != Ok(None),
    return: Error(Failed("the authorization server's issuer has a query")),
  )
  use candidates <- result.try(metadata_locations(issuer))
  use metadata <- result.try(first_document(
    server,
    candidates,
    issued_by(issuer),
    no_metadata,
  ))
  use metadata <- result.try(usable_metadata(server, metadata))
  Ok(#(issuer, metadata))
}

/// The authorization server of a server without protected resource
/// metadata, at its origin (2025-03-26 basic/authorization, "Authorization
/// Base URL"): its RFC 8414 metadata, else the default endpoints when it
/// publishes none ("Fallbacks for Servers without Metadata Discovery").
/// Only a server whose settings pin one of `origin_sign_in_versions` signs
/// in there; for any other, protected resource metadata is required.
/// Metadata albedo cannot use fails rather than falling back.
fn origin_authorization_server(
  server: targets.Server,
  pinned: Option(String),
) -> Result(#(String, Object), Failure) {
  use version <- result.try(
    list.find(origin_sign_in_versions, fn(version) { pinned == Some(version) })
    |> result.replace_error(no_resource_metadata),
  )
  use #(origin, _, _) <- result.try(located(targets.url(server)))
  use candidates <- result.try(metadata_locations(origin))
  // 2025-03-26 basic/authorization, "Server Metadata Discovery Headers".
  let headers = [#("mcp-protocol-version", version)]
  case published(server, candidates, issued_by(origin), headers) {
    Found(metadata) -> {
      use metadata <- result.try(usable_metadata(server, metadata))
      Ok(#(origin, metadata))
    }
    Absent ->
      case default_endpoints_allowed(targets.url(server)) {
        True ->
          Ok(#(
            origin,
            dict.from_list([
              #(
                "authorization_endpoint",
                dynamic.string(origin <> "/authorize"),
              ),
              #("token_endpoint", dynamic.string(origin <> "/token")),
              #("registration_endpoint", dynamic.string(origin <> "/register")),
            ]),
          ))
        False -> Error(plaintext_defaults)
      }
    Unusable -> Error(no_metadata)
  }
}

const plaintext_defaults =
  Failed(
    "the server publishes no authorization server metadata, and albedo signs in at its default endpoints only over https",
  )

/// Whether a server at `url` may sign in at the 2025-03-26 default
/// endpoints, which inherit its scheme: over https, or over plain http only
/// at a loopback address, where a local server is tested (2025-03-26
/// basic/authorization, "All authorization endpoints MUST be served over
/// HTTPS"). An editor's server, whose URL is not the user's choice, signs in
/// only where this holds.
pub fn default_endpoints_allowed(url: String) -> Bool {
  case uri.parse(url) {
    Ok(uri.Uri(scheme: Some(scheme), host: Some(host), ..)) ->
      case string.lowercase(scheme) {
        "https" -> True
        "http" -> loopback(host)
        _ -> False
      }
    _ -> False
  }
}

fn loopback(host: String) -> Bool {
  let host = targets.canonical_host(host)
  case host, string.split(host, ".") {
    "localhost", _ | "::1", _ -> True
    _, ["127", second, third, fourth] ->
      list.all([second, third, fourth], octet)
    _, _ -> False
  }
}

fn octet(part: String) -> Bool {
  use <- bool.guard(
    string.starts_with(part, "+")
      || string.starts_with(part, "-")
      || { part != "0" && string.starts_with(part, "0") },
    False,
  )
  case int.parse(part) {
    Ok(value) -> value >= 0 && value <= 255
    Error(Nil) -> False
  }
}

/// RFC 8414 metadata, then OpenID Connect discovery, as the spec orders them
/// for an issuer with and without a path.
fn metadata_locations(issuer: String) -> Result(List(String), Failure) {
  use #(origin, path, _) <- result.map(located(issuer))
  case path {
    "" -> [
      origin <> "/.well-known/oauth-authorization-server",
      origin <> "/.well-known/openid-configuration",
    ]
    _ -> [
      origin <> "/.well-known/oauth-authorization-server" <> path,
      origin <> "/.well-known/openid-configuration" <> path,
      origin <> path <> "/.well-known/openid-configuration",
    ]
  }
}

/// A metadata document is only used for the issuer it was asked for.
fn issued_by(issuer: String) -> fn(Object) -> Bool {
  fn(document) { protocol.field(document, "issuer") == dynamic.string(issuer) }
}

/// Metadata whose endpoints albedo may use and that offers PKCE with S256.
fn usable_metadata(
  server: targets.Server,
  metadata: Object,
) -> Result(Object, Failure) {
  use _ <- result.try(
    list.try_each(
      ["authorization_endpoint", "token_endpoint", "registration_endpoint"],
      fn(key) {
        let value = protocol.field(metadata, key)
        case decode.run(value, decode.string) {
          Ok(endpoint) if key == "authorization_endpoint" -> {
            use _ <- result.try(allowed_endpoint(server, endpoint))
            unset(endpoint)
          }
          Ok(endpoint) -> allowed_endpoint(server, endpoint)
          Error(_) ->
            case key == "registration_endpoint" && value == term.json_null() {
              True -> Ok(Nil)
              False ->
                Error(Failed("the authorization server metadata has no " <> key))
            }
        }
      },
    ),
  )
  let methods =
    protocol.decode_field(
      metadata,
      "code_challenge_methods_supported",
      decode.list(decode.dynamic),
    )
  case methods {
    Ok(methods) ->
      case list.contains(methods, dynamic.string("S256")) {
        True -> Ok(metadata)
        False -> Error(no_pkce)
      }
    Error(Nil) -> Error(no_pkce)
  }
}

/// The parameters `oauth.authorize` adds to the authorization endpoint.
const authorize_parameters = [
  "response_type", "client_id", "redirect_uri", "state", "code_challenge",
  "code_challenge_method", "resource", "scope",
]

/// Refuses an authorization endpoint whose query already holds a parameter
/// albedo sets, in any case: a server that takes the first of repeated
/// parameters would read the endpoint's instead (OAuth 2.1 section 3.1).
fn unset(endpoint: String) -> Result(Nil, Failure) {
  let names = case uri.parse(endpoint) {
    Ok(uri.Uri(query: Some(query), ..)) ->
      uri.parse_query(query)
      |> result.map(list.map(_, fn(pair) { string.lowercase(pair.0) }))
    Ok(_) -> Ok([])
    Error(Nil) -> Error(Nil)
  }
  case names {
    Ok(names) ->
      case list.any(names, list.contains(authorize_parameters, _)) {
        False -> Ok(Nil)
        True ->
          Error(Failed(
            "the authorization endpoint already carries a parameter albedo sets",
          ))
      }
    Error(Nil) -> Error(Failed("the authorization server named an invalid URL"))
  }
}

fn first_document(
  server: targets.Server,
  candidates: List(String),
  valid: fn(Object) -> Bool,
  missing: Failure,
) -> Result(Object, Failure) {
  case published(server, candidates, valid, []) {
    Found(document) -> Ok(document)
    Absent | Unusable -> Error(missing)
  }
}

/// The first document of `candidates`, read in order for the sign-in to
/// `server`, that `valid` accepts. A document it refuses, or any other answer,
/// does not end the search.
fn published(
  server: targets.Server,
  candidates: List(String),
  valid: fn(Object) -> Bool,
  headers: List(#(String, String)),
) -> Published {
  use seen, candidate <- list.fold_until(candidates, Absent)
  case object_at(server, candidate, headers) {
    Ok(Some(document)) ->
      case valid(document) {
        True -> list.Stop(Found(document))
        False -> list.Continue(Unusable)
      }
    Ok(None) -> list.Continue(seen)
    Error(Nil) -> list.Continue(Unusable)
  }
}

/// The JSON object at `url`, None when it answered 404 Not Found, the answer
/// the 2025-03-26 discovery flow treats as metadata not published, or Error
/// for any other answer or none.
fn object_at(
  server: targets.Server,
  url: String,
  headers: List(#(String, String)),
) -> Result(Option(Object), Nil) {
  case protocol.fetch_json(server, "get", url, headers, None) {
    Ok(#(200, Some(answer))) ->
      decode.run(answer, protocol.object_decoder())
      |> result.map(Some)
      |> result.replace_error(Nil)
    Ok(#(404, _)) -> Ok(None)
    _ -> Error(Nil)
  }
}

/// Authorization server endpoints must use https (2025-11-25
/// basic/authorization, "Communication Security"). A server the user reaches
/// over plain http on a network they trust may name plain http ones too.
/// None may lead to a special-purpose address off the server's own host, and
/// none is longer than a sign-in record keeps.
fn allowed_endpoint(
  server: targets.Server,
  endpoint: String,
) -> Result(Nil, Failure) {
  use <- bool.guard(
    when: !protocol.url_allowed(endpoint)
      || string.code_unit_size(endpoint) > protocol.max_url_bytes,
    return: Error(Failed("the authorization server named an invalid URL")),
  )
  use <- bool.guard(
    when: !targets.allowed(server, endpoint),
    return: Error(Failed(targets.refusal)),
  )
  let endpoint = string.lowercase(endpoint)
  let url = string.lowercase(targets.url(server))
  use <- bool.guard(
    when: string.starts_with(endpoint, "https://")
      || string.starts_with(url, "http://"),
    return: Ok(Nil),
  )
  Error(Failed("the authorization server must use https"))
}

fn located(url: String) -> Result(#(String, String, uri.Uri), Failure) {
  protocol.located(url) |> result.replace_error(Broken)
}
