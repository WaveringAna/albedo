//// OAuth for streamable HTTP MCP servers, as the MCP authorization spec asks
//// (2025-11-25 and 2026-07-28 basic/authorization): Protected Resource
//// Metadata discovery (RFC 9728), authorization server metadata (RFC 8414 and
//// OpenID Connect discovery, in the spec's order), a configured client or
//// Dynamic Client Registration (RFC 7591), the authorization code flow with
//// PKCE S256 and the resource parameter (RFC 8707), refresh, and step-up on
//// insufficient_scope. `oauth_discovery` finds where a sign-in goes, the own
//// origin of a server whose settings pin 2025-03-26 included. The sign-in
//// service (oauth_flows) runs the browser half: its loopback listener, state
//// check and paste race.
////
//// Each server's sign-in lives in creds.json, never in extension settings:
//// `oauth_store` says where. Its `state` is needs_sign_in, signed_in or
//// signed_out. Its `resource` is the server URL it belongs to, so a record
//// left by a server of the same name at another URL is never sent anywhere.

import albedo_bytes/term
import albedo_clock
import albedo_env/log
import albedo_ext_mcp/client
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/oauth/oauth_discovery as discovery
import albedo_ext_mcp/oauth/oauth_protocol.{
  type Failure, type Object, Broken, Failed, MetadataInvalid, Refused, Tokens,
  Unasked, Unregistered,
} as protocol
import albedo_ext_mcp/oauth/oauth_store.{
  type Store, Candidate, RequireConfigured,
}
import albedo_ext_mcp/oauth/oauth_targets as targets
import albedo_file
import albedo_http/buffered
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/oauth
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

const skew_ms = 60_000

const refresh_wait_ms = 30_000

/// What discovery found for one server, everything a sign-in needs before
/// the browser opens.
pub opaque type Plan {
  Plan(
    home: String,
    store: Store,
    url: String,
    /// The server as its sign-in's targets are judged, its host resolved
    /// once when discovery started.
    server: targets.Server,
    resource: String,
    metadata_url: Dynamic,
    issuer: String,
    metadata: Object,
    client: ClientSource,
    scope: Option(String),
  )
}

/// How albedo is known to the authorization server. A configured client's
/// `issuer` is the authorization server it is bound to, None until its first
/// sign-in binds it.
type ClientSource {
  Configured(id: String, secret: Dynamic, issuer: Option(String))
  Register(endpoint: String)
}

/// A client albedo authenticates as: its id, its secret or null, and how the
/// token endpoint expects the secret.
type Registered {
  Registered(id: String, secret: Dynamic, method: Dynamic)
}

// ---- tokens for requests ------------------------------------------------

/// The client.Auth for one configured server's OAuth sign-in in `home`.
/// `sent` is what the server is sent besides a token (`servers.sent`), which
/// nothing a challenge says keeps.
pub fn auth(
  home: String,
  name: String,
  url: String,
  sent: List(String),
) -> client.Auth {
  auth_in(home, oauth_store.Configured(name, RequireConfigured), url, sent)
}

/// The client.Auth for an unpublished `PATCH /settings/mcp` candidate probe.
pub fn candidate_auth(
  home: String,
  name: String,
  url: String,
  sent: List(String),
) -> client.Auth {
  auth_in(home, oauth_store.Configured(name, Candidate), url, sent)
}

/// The client.Auth for the server at `url` whose sign-in `store` holds.
fn auth_in(
  home: String,
  store: Store,
  url: String,
  sent: List(String),
) -> client.Auth {
  editor_auth(home, store, url, sent, fn(_) { Nil })
}

/// `auth_in` for an editor server: a challenge to one without a sign-in of
/// its own writes nothing and goes to `remember` instead.
pub fn editor_auth(
  home: String,
  store: Store,
  url: String,
  sent: List(String),
  remember: fn(editor_mcp.Challenge) -> Nil,
) -> client.Auth {
  client.Auth(
    fn(refused) { access_in(home, store, url, refused) },
    fn(status, challenge) {
      challenged(home, store, url, status, challenge, sent, remember)
    },
  )
}

/// The bearer token for the next request to `url`: None when the server has
/// no sign-in, or Error with the reason when it needs one. `rejected` is the
/// token the server just refused with 401, which is refreshed once unless
/// another request already replaced it. Refreshes of one server are
/// single-flight. A refresh refused because the grant or the client is gone
/// marks the server as needing sign-in instead of trying again.
pub fn access(
  home: String,
  name: String,
  url: String,
  rejected: Option(String),
) -> Result(Option(String), String) {
  access_in(
    home,
    oauth_store.Configured(name, RequireConfigured),
    url,
    rejected,
  )
}

fn access_in(
  home: String,
  store: Store,
  url: String,
  rejected: Option(String),
) -> Result(Option(String), String) {
  use saved <- result.try(current(home, store, url))
  case saved {
    None -> Ok(None)
    Some(saved) ->
      case usable(saved, rejected), store {
        Ok(Some(token)), _ -> Ok(Some(token))
        Ok(None), _ -> refreshed(home, store, url, rejected)
        // An editor server's record without tokens, such as the client a
        // cancelled sign-in registered, sends none: the server says whether
        // it needs one.
        Error(_), oauth_store.Editor(..) -> Ok(None)
        Error(reason), _ -> Error(reason)
      }
  }
}

/// This server's sign-in record for a request, read with its configured
/// client. A sign-in at another issuer than the one that client is bound to
/// is never used: the server asks for a sign-in instead and the record loses
/// its tokens.
fn current(
  home: String,
  store: Store,
  url: String,
) -> Result(Option(Object), String) {
  let found = {
    use secrets <- result.try(oauth_store.secrets(home, store))
    use saved <- result.map(oauth_store.owned(store, secrets, url))
    #(secrets, saved)
  }
  case found {
    Error(Nil) -> Ok(None)
    Ok(#(secrets, saved)) ->
      case from_binding(secrets, saved) {
        Ok(Nil) -> Ok(Some(saved))
        Error(reason) -> refused_elsewhere(home, store, url, reason)
      }
  }
}

/// Error with the reason when `record` is a sign-in at another issuer than
/// the one the client configured in `secrets` is bound to.
fn from_binding(secrets: Dynamic, record: Object) -> Result(Nil, String) {
  case configured_in(secrets) {
    Some(Configured(issuer: Some(bound), ..)) ->
      case
        protocol.text(record, "state") == Some("signed_in")
        && protocol.text(record, "issuer") != Some(bound)
      {
        True ->
          Error(
            "the saved sign-in is not from "
            <> bound
            <> ", which the configured OAuth client is bound to; sign in again",
          )
        False -> Ok(Nil)
      }
    _ -> Ok(Nil)
  }
}

/// Error(reason), after dropping the tokens of this server's record when,
/// under the settings lock, it is a sign-in from another issuer than the
/// configured client's binding.
fn refused_elsewhere(
  home: String,
  store: Store,
  url: String,
  reason: String,
) -> Result(a, String) {
  use _ <- result.try(
    oauth_store.update_checked(home, store, url, fn(secrets, record) {
      case from_binding(secrets, record) {
        Ok(Nil) -> Ok(record)
        Error(dropped) -> Ok(needs_sign_in(record, dropped))
      }
    }),
  )
  Error(reason)
}

/// Ok(Some(token)) for a token worth sending, Ok(None) for one to refresh.
fn usable(
  saved: Object,
  rejected: Option(String),
) -> Result(Option(String), String) {
  case protocol.text(saved, "state"), protocol.text(saved, "access") {
    Some("signed_in"), Some(token) -> {
      let fresh = case protocol.decode_field(saved, "expires", decode.int) {
        Ok(expires) -> expires - albedo_clock.system_ms() > skew_ms
        Error(Nil) -> True
      }
      case fresh, rejected {
        True, None -> Ok(Some(token))
        True, Some(other) if other != token -> Ok(Some(token))
        _, _ -> Ok(None)
      }
    }
    _, _ -> Error(reason(saved))
  }
}

fn refreshed(
  home: String,
  store: Store,
  url: String,
  rejected: Option(String),
) -> Result(Option(String), String) {
  let run = fn() {
    use saved <- result.try(current(home, store, url))
    case saved {
      None -> Ok(None)
      Some(saved) ->
        case usable(saved, rejected) {
          Ok(Some(token)) -> Ok(Some(token))
          Error(reason) -> Error(reason)
          Ok(None) -> refresh(home, store, url, saved, rejected)
        }
    }
  }
  case
    albedo_file.with_lock(
      oauth_store.lock(home, store),
      albedo_file.Within(refresh_wait_ms),
      run,
    )
  {
    Ok(answer) -> answer
    Error(Nil) -> Error("the sign-in is still refreshing")
  }
}

fn refresh(
  home: String,
  store: Store,
  url: String,
  saved: Object,
  rejected: Option(String),
) -> Result(Option(String), String) {
  case protocol.text(saved, "refresh") {
    Some(refresh_token) ->
      refresh_with_token(home, store, url, saved, rejected, refresh_token)
    None -> {
      let reason = "the sign-in expired; sign in again"
      use _ <- result.try(
        oauth_store.update(home, store, url, fn(current) {
          needs_sign_in(current, reason)
        }),
      )
      Error(reason)
    }
  }
}

/// Refreshes `saved` at the token endpoint it signed in at. The settings lock
/// is not held across the request, so the answer is applied under that lock
/// only to the record the refresh read: one whose refresh token and client are
/// still the ones it sent. A newer sign-in, or a refresh that already replaced
/// them, keeps its own tokens and registration, and its access token is
/// returned instead. A refresh in flight when the configured client is bound to
/// another issuer still goes to the issuer `saved` came from, and its answer is
/// discarded and the record loses its tokens.
fn refresh_with_token(
  home: String,
  store: Store,
  url: String,
  saved: Object,
  rejected: Option(String),
  refresh_token: String,
) -> Result(Option(String), String) {
  let resource =
    dict.get(saved, "resourceParameter")
    |> result.unwrap(dynamic.string(url))
  use resource <- result.try(
    decode.run(resource, decode.string)
    |> result.replace_error("MCP OAuth resourceParameter must be a string"),
  )
  let form = [
    #("grant_type", "refresh_token"),
    #("refresh_token", refresh_token),
    #("resource", resource),
  ]
  let read = fn(current) {
    protocol.text(current, "refresh") == Some(refresh_token)
    && protocol.text(current, "clientId") == protocol.text(saved, "clientId")
  }
  case protocol.token_request(targets.server(url), saved, form) {
    Tokens(tokens) -> {
      let next =
        protocol.with_tokens(saved, tokens, protocol.field(saved, "scope"))
      settle(home, store, url, read, fn(secrets, _) {
        case from_binding(secrets, next) {
          Ok(Nil) -> #(next, Ok(protocol.text(next, "access")))
          Error(reason) -> #(needs_sign_in(next, reason), Error(reason))
        }
      })
    }
    Refused(_) -> expired(home, store, url, read, fn(record) { record })
    // The registration is gone with the client, so the next sign-in
    // registers again. Only the registration this refresh used goes; one a
    // newer sign-in saved stays.
    Unregistered(_) -> {
      let drop = fn(record) {
        case protocol.text(saved, "issuer"), protocol.text(saved, "clientId") {
          Some(issuer), Some(id) -> without_registration(record, issuer, id)
          _, _ -> record
        }
      }
      expired(home, store, url, read, drop)
    }
    Unasked(reason) ->
      // The authorization server could not be asked: a token that has
      // not been refused yet is still worth sending.
      case rejected, protocol.text(saved, "access") {
        None, Some(token) -> Ok(Some(token))
        _, _ -> Error("could not refresh the sign-in: " <> reason)
      }
    // No refresh can succeed, so the expired token is not sent.
    MetadataInvalid(reason) -> Error(reason)
  }
}

/// Applies a refresh's answer under the settings lock when the record is
/// still the one the refresh `read`; else sends the newer record's token.
fn settle(
  home: String,
  store: Store,
  url: String,
  read: fn(Object) -> Bool,
  answer: fn(Dynamic, Object) -> #(Object, Result(Option(String), String)),
) -> Result(Option(String), String) {
  oauth_store.update_checked_with(home, store, url, fn(secrets, current) {
    case read(current) {
      True -> Ok(answer(secrets, current))
      False -> Ok(#(current, Ok(protocol.text(current, "access"))))
    }
  })
  |> result.flatten
}

/// Error after the record loses its tokens and what `drop` takes from it,
/// for a refresh the authorization server refused for good, when the record
/// is still the one the refresh `read`.
fn expired(
  home: String,
  store: Store,
  url: String,
  read: fn(Object) -> Bool,
  drop: fn(Object) -> Object,
) -> Result(Option(String), String) {
  let reason = "the saved sign-in expired; sign in again"
  use _, current <- settle(home, store, url, read)
  #(drop(needs_sign_in(current, reason)), Error(reason))
}

/// Records what a 401 or 403 from the server says and returns the reason the
/// request cannot go on. A 401 to a server without a sign-in, or one whose
/// token was refused even after a refresh, needs sign-in. A 403
/// insufficient_scope keeps the token and asks for the wider scope, the
/// union of what was asked before and what the challenge names (2026-07-28
/// basic/authorization, "Step-Up Authorization Flow"). Nothing kept or said
/// holds a token or anything in `sent`. An editor server without a sign-in
/// of its own writes nothing: its challenge goes to `remember`.
fn challenged(
  home: String,
  store: Store,
  url: String,
  status: Int,
  header: String,
  sent: List(String),
  remember: fn(editor_mcp.Challenge) -> Nil,
) -> String {
  let challenge = protocol.parse_challenge(header)
  // Kept only when discovery could use it.
  let metadata =
    dict.get(challenge, "resource_metadata")
    |> result.try(metadata_url)
    |> option.from_result
  let prior = oauth_store.record(home, store, url)
  let withheld =
    list.filter_map(["access", "refresh"], fn(key) {
      option.then(prior, protocol.text(_, key)) |> option.to_result(Nil)
    })
    |> list.append(sent)
  let scope = case
    dict.get(challenge, "scope") |> result.map(scopes(_, withheld))
  {
    Ok("") | Error(Nil) -> None
    Ok(scope) -> Some(scope)
  }
  case store, prior {
    oauth_store.Editor(..), None -> {
      remember(editor_mcp.Challenge(metadata, scope))
      "the server asks you to sign in"
    }
    _, _ ->
      case status, dict.get(challenge, "error") {
        403, Ok("insufficient_scope") -> {
          let wider =
            protocol.union(option.then(prior, protocol.requested), scope)
            |> scopes(withheld)
          let reason =
            open_failure.line(
              "the server needs wider access ("
                <> wider
                <> "); sign in again to grant it",
              withheld,
            )
          let saved =
            oauth_store.update(home, store, url, fn(current) {
              current
              |> dict.insert("stepUp", dynamic.string(wider))
              |> dict.insert("reason", dynamic.string(reason))
              |> with_challenge(metadata, None)
            })
          case saved {
            Ok(_) -> reason
            Error(error) -> error
          }
        }
        _, _ -> {
          let reason = case option.then(prior, protocol.text(_, "state")) {
            Some("signed_in") ->
              "the server refused the saved sign-in; sign in again"
            Some("signed_out") -> "signed out"
            _ -> "the server asks you to sign in"
          }
          let saved =
            oauth_store.update(home, store, url, fn(current) {
              needs_sign_in(current, reason) |> with_challenge(metadata, scope)
            })
          case saved {
            Ok(_) -> reason
            Error(error) -> error
          }
        }
      }
  }
}

/// A challenge's `resource_metadata` when it is a URL albedo may fetch and
/// at most `protocol.max_url_bytes`; anything else is dropped.
fn metadata_url(value: String) -> Result(String, Nil) {
  use <- bool.guard(
    when: !protocol.url_allowed(value)
      || string.code_unit_size(value) > protocol.max_url_bytes,
    return: Error(Nil),
  )
  Ok(value)
}

/// The scope tokens of `value` that hold none of `withheld`, compared without
/// case and percent-decoded: a server may name anything in a challenge, and
/// this is saved and shown.
fn scopes(value: String, withheld: List(String)) -> String {
  let withheld =
    list.filter(withheld, fn(secret) { secret != "" })
    |> list.map(string.lowercase)
  protocol.scope_tokens(value)
  |> list.filter(fn(word) {
    let forms = [
      string.lowercase(word),
      uri.percent_decode(word) |> result.unwrap(word) |> string.lowercase,
    ]
    !list.any(withheld, fn(secret) {
      list.any(forms, string.contains(_, secret))
    })
  })
  |> string.join(" ")
}

fn store_is_editor(store: Store) -> Bool {
  case store {
    oauth_store.Editor(..) -> True
    oauth_store.Configured(..) -> False
  }
}

/// What an editor server without a record is known by: the challenge its
/// overlay kept, if any.
fn challenge_record(challenge: Option(editor_mcp.Challenge)) -> Object {
  case challenge {
    None -> dict.new()
    Some(editor_mcp.Challenge(resource_metadata:, scope:)) ->
      with_challenge(dict.new(), resource_metadata, scope)
  }
}

fn with_challenge(
  saved: Object,
  metadata: Option(String),
  scope: Option(String),
) -> Object {
  let keep = fn(saved, key, value) {
    case value {
      Some(value) -> dict.insert(saved, key, dynamic.string(value))
      None -> saved
    }
  }
  saved
  |> keep("resourceMetadata", metadata)
  |> keep("challengeScope", scope)
}

fn needs_sign_in(saved: Object, reason: String) -> Object {
  saved
  |> dict.drop(["access", "refresh", "expires"])
  |> dict.insert("state", dynamic.string("needs_sign_in"))
  |> dict.insert("reason", dynamic.string(reason))
}

/// A record whose tokens are dropped by the user. What the server asked for
/// and the client it registered stay for the next sign-in.
pub fn signed_out(saved: Dynamic) -> Dynamic {
  let saved = case decode.run(saved, protocol.object_decoder()) {
    Ok(saved) ->
      dict.drop(saved, ["access", "refresh", "expires", "reason", "label"])
    Error(_) -> dict.new()
  }
  saved
  |> dict.insert("state", dynamic.string("signed_out"))
  |> protocol.to_dynamic
}

fn reason(saved: Object) -> String {
  case protocol.text(saved, "state"), protocol.text(saved, "reason") {
    Some("signed_out"), _ -> "signed out"
    _, Some(reason) -> reason
    _, None -> "the server asks you to sign in"
  }
}

// ---- sign-in ------------------------------------------------------------

/// Everything a sign-in needs before the browser opens: the server's
/// protected resource metadata, its authorization server's metadata, the
/// scope to ask for and how albedo is known to that server.
pub fn discover(home: String, name: String) -> Result(Plan, String) {
  discover_in(home, oauth_store.Configured(name, RequireConfigured))
}

/// `discover` for the server whose sign-in `store` holds.
fn discover_in(home: String, store: Store) -> Result(Plan, String) {
  discover_with(home, store, None)
}

/// `discover_in` with the last challenge an editor server answered with,
/// which its overlay holds in memory while the server has no record. Once it
/// has one, the record's challenge, which later challenges update, is used.
pub fn discover_with(
  home: String,
  store: Store,
  challenge: Option(editor_mcp.Challenge),
) -> Result(Plan, String) {
  answer("could not prepare the sign-in", fn() {
    use #(url, pinned) <- result.try(oauth_store.server_url(home, store))
    use <- bool.guard(
      when: !protocol.url_allowed(url),
      return: Error(Failed(protocol.url_refusal)),
    )
    let server = targets.server(url)
    let saved = case oauth_store.record(home, store, url) {
      Some(saved) -> saved
      None -> challenge_record(challenge)
    }
    let named = protocol.field(saved, "resourceMetadata")
    use found <- result.try(discovery.protected_resource(server, named))
    // Only a configured server's settings can pin a version that signs in
    // without protected resource metadata.
    use <- bool.guard(
      when: found == None && store_is_editor(store),
      return: Error(Failed(
        "the server publishes no protected resource metadata, which an editor's MCP server needs to sign in",
      )),
    )
    let resource = option.unwrap(found, dict.new())
    use parameter <- result.try(resource_parameter(url, found))
    use #(issuer, metadata) <- result.try(discovery.authorization_server(
      server,
      found,
      pinned,
    ))
    use source <- result.try(client_source(home, store, metadata))
    use _ <- result.try(bound(source, issuer))
    use scope <- result.try(scope(saved, resource, metadata))
    Ok(Plan(
      home:,
      store:,
      url:,
      server:,
      resource: parameter,
      metadata_url: named,
      issuer:,
      metadata:,
      client: source,
      scope:,
    ))
  })
}

/// The resource parameter: for a server that publishes no resource
/// metadata, its URL; else the metadata's `resource` when the server URL is
/// it or lies under it (RFC 9728 section 3.3).
fn resource_parameter(
  url: String,
  found: Option(Object),
) -> Result(String, Failure) {
  use server <- result.try(
    protocol.canonical(url) |> result.replace_error(Broken),
  )
  case option.map(found, protocol.text(_, "resource")) {
    None -> Ok(server)
    Some(Some(resource)) -> {
      use canonical_resource <- result.try(
        protocol.canonical(resource) |> result.replace_error(Broken),
      )
      case protocol.within(server, canonical_resource) {
        True -> Ok(canonical_resource)
        False -> Error(Failed("the server's metadata names another resource"))
      }
    }
    Some(None) -> Error(Failed("the server's metadata names no valid resource"))
  }
}

/// Whether albedo opens and signs in to a server at `url`
/// (`oauth_protocol.url_allowed`).
pub fn url_allowed(url: String) -> Bool {
  protocol.url_allowed(url)
}

/// Whether a saved server URL keeps its server listable, disablable and
/// removable (`oauth_protocol.plain_url`).
pub fn plain_url(url: String) -> Bool {
  protocol.plain_url(url)
}

pub const url_refusal = protocol.url_refusal

/// The scope to ask for: a pending step-up, else the 401's scopes with those
/// granted before, else the resource's scopes_supported (2026-07-28
/// basic/authorization, "Scope Selection Strategy"), with offline_access when
/// the authorization server lists it, so a refresh token may come back.
fn scope(
  saved: Object,
  resource: Object,
  metadata: Object,
) -> Result(Option(String), Failure) {
  use base <- result.try(case protocol.requested(saved) {
    Some(scope) -> Ok(Some(scope))
    None ->
      case
        protocol.decode_field(
          resource,
          "scopes_supported",
          decode.list(decode.dynamic),
        )
      {
        Ok([_, ..] as scopes) ->
          list.try_map(scopes, fn(scope) { decode.run(scope, decode.string) })
          |> result.map(fn(scopes) {
            Some(string.join(
              protocol.scope_tokens(string.join(scopes, " ")),
              " ",
            ))
          })
          |> result.replace_error(Broken)
        _ -> Ok(None)
      }
  })
  let offline =
    protocol.decode_field(
      metadata,
      "scopes_supported",
      decode.list(decode.dynamic),
    )
    |> result.unwrap([])
    |> list.contains(dynamic.string("offline_access"))
  Ok(case base, offline {
    None, True -> Some("offline_access")
    None, False -> None
    Some(base), True -> Some(protocol.union(Some(base), Some("offline_access")))
    Some(base), False -> Some(base)
  })
}

/// How albedo is known to the authorization server, in the spec's order
/// (2026-07-28 basic/authorization/client-registration): a client the user
/// configured for this server, then Dynamic Client Registration. Client ID
/// Metadata Documents come between them in the spec, but they need an https
/// URL albedo can host the document at, and a local daemon has none.
fn client_source(
  home: String,
  store: Store,
  metadata: Object,
) -> Result(ClientSource, Failure) {
  case configured_client(home, store) {
    Some(source) -> Ok(source)
    None ->
      case
        protocol.decode_field(metadata, "registration_endpoint", decode.string)
      {
        Ok(endpoint) -> Ok(Register(endpoint))
        Error(Nil) ->
          Error(
            Failed(case store {
              oauth_store.Editor(..) ->
                "the authorization server offers no client registration, which an editor's MCP server signs in with"
              oauth_store.Configured(..) ->
                "the authorization server offers no client registration; configure a client id for this server"
            }),
          )
      }
  }
}

fn configured_client(home: String, store: Store) -> Option(ClientSource) {
  oauth_store.secrets(home, store)
  |> option.from_result
  |> option.then(configured_in)
}

/// The client configured in one server's `secrets`, if any.
fn configured_in(secrets: Dynamic) -> Option(ClientSource) {
  let configured = {
    use configured <- result.try(
      decode.run(secrets, decode.at(["oauthClient"], protocol.object_decoder()))
      |> result.replace_error(Nil),
    )
    use id <- result.try(option.to_result(client_id(configured), Nil))
    Ok(Configured(
      id,
      dict.get(configured, "clientSecret") |> result.unwrap(term.json_null()),
      protocol.text(configured, "issuer"),
    ))
  }
  option.from_result(configured)
}

/// Refuses a configured client bound to another authorization server
/// (2026-07-28 basic/authorization/client-registration, "Authorization Server
/// Binding"). An unbound one is offered, and its first sign-in binds it.
fn bound(source: ClientSource, issuer: String) -> Result(Nil, Failure) {
  case source {
    Configured(issuer: Some(owner), ..) if owner != issuer ->
      Error(Failed(
        "the configured OAuth client belongs to "
        <> owner
        <> ", but this server now signs in at "
        <> issuer
        <> "; update or remove the client",
      ))
    _ -> Ok(Nil)
  }
}

/// The authorize URL for one grant, registering albedo first when the
/// authorization server has no client for this redirect yet.
pub fn authorize(plan: Plan, grant: oauth.Grant) -> Result(String, String) {
  answer("could not start the sign-in", fn() {
    use registered <- result.try(registered(plan, grant.redirect))
    let query =
      list.append(
        [
          #("response_type", "code"),
          #("client_id", registered.id),
          #("redirect_uri", grant.redirect),
          #("code_challenge", grant.challenge),
          #("code_challenge_method", "S256"),
          #("state", grant.state),
          #("resource", plan.resource),
        ],
        case plan.scope {
          Some(scope) -> [#("scope", scope)]
          None -> []
        },
      )
    use endpoint <- result.try(
      protocol.decode_field(
        plan.metadata,
        "authorization_endpoint",
        decode.string,
      )
      |> result.replace_error(Broken),
    )
    let separator = case string.contains(endpoint, "?") {
      True -> "&"
      False -> "?"
    }
    Ok(endpoint <> separator <> oauth.form_query(query))
  })
}

/// The configured client, a registration this authorization server issued
/// for `redirect`, or a new one (RFC 7591), kept per issuer so another
/// authorization server never sees it.
fn registered(plan: Plan, redirect: String) -> Result(Registered, Failure) {
  case plan.client {
    Configured(id, secret, _) -> {
      // A sign-in for an earlier configuration of the server must not bind
      // the client its current one uses.
      use _ <- result.try(
        oauth_store.still_current(plan.home, plan.store, plan.url)
        |> result.map_error(Failed),
      )
      // Read again: a sign-in that finished since discovery may have bound
      // the client to another authorization server.
      use current <- result.try(
        configured_client(plan.home, plan.store)
        |> option.to_result(Failed(
          "the configured OAuth client was removed; sign in again",
        )),
      )
      use _ <- result.try(case current {
        Configured(current_id, _, _) if current_id != id ->
          Error(Failed("the configured OAuth client changed; sign in again"))
        _ -> Ok(Nil)
      })
      use _ <- result.try(bound(current, plan.issuer))
      Ok(Registered(
        id,
        secret,
        dynamic.string(case secret == term.json_null() {
          True -> "none"
          False -> "client_secret_basic"
        }),
      ))
    }
    Register(endpoint) -> {
      use _ <- result.try(
        oauth_store.still_current(plan.home, plan.store, plan.url)
        |> result.map_error(Failed),
      )
      use _ <- result.try(case configured_client(plan.home, plan.store) {
        Some(_) ->
          Error(Failed("a configured OAuth client was added; sign in again"))
        None -> Ok(Nil)
      })
      let saved =
        oauth_store.record(plan.home, plan.store, plan.url)
        |> option.then(fn(saved) {
          decode.run(
            saved |> protocol.to_dynamic,
            decode.at(["registration"], protocol.object_decoder()),
          )
          |> option.from_result
        })
        |> option.then(fn(registration) {
          case
            protocol.text(registration, "issuer") == Some(plan.issuer)
            && protocol.text(registration, "redirectUri") == Some(redirect)
          {
            True -> Some(registration)
            False -> None
          }
        })
      case saved {
        Some(registration) ->
          case protocol.text(registration, "clientId") {
            Some(id) ->
              Ok(Registered(
                id,
                dict.get(registration, "clientSecret")
                  |> result.unwrap(term.json_null()),
                dict.get(registration, "authMethod")
                  |> result.unwrap(dynamic.string("none")),
              ))
            None -> Error(Broken)
          }
        None -> register(plan, endpoint, redirect)
      }
    }
  }
}

fn register(
  plan: Plan,
  endpoint: String,
  redirect: String,
) -> Result(Registered, Failure) {
  let request = [
    #("client_name", json.string("albedo")),
    #("redirect_uris", json.array([redirect], json.string)),
    #(
      "grant_types",
      json.array(["authorization_code", "refresh_token"], json.string),
    ),
    #("response_types", json.array(["code"], json.string)),
    #("token_endpoint_auth_method", json.string("none")),
    #("application_type", json.string("native")),
  ]
  let request = case plan.scope {
    Some(scope) -> [#("scope", json.string(scope)), ..request]
    None -> request
  }
  let body = json.object(request) |> json.to_string
  case
    protocol.fetch_json(
      plan.server,
      "post",
      endpoint,
      [],
      Some(buffered.Body("application/json", bit_array.from_string(body))),
    )
  {
    Ok(#(status, Some(answer))) if status == 200 || status == 201 ->
      case decode.run(answer, protocol.object_decoder()) {
        Ok(answer) -> save_registration(plan, redirect, answer, status)
        Error(_) ->
          Error(
            Failed(protocol.described(
              "client registration",
              status,
              Some(answer),
            )),
          )
      }
    Ok(#(status, answer)) ->
      Error(Failed(protocol.described("client registration", status, answer)))
    Error(reason) -> Error(Failed(reason))
  }
}

fn save_registration(
  plan: Plan,
  redirect: String,
  answer: Object,
  status: Int,
) -> Result(Registered, Failure) {
  use id <- result.try(
    protocol.text(answer, "client_id")
    |> option.to_result(
      Failed(protocol.described(
        "client registration",
        status,
        Some(protocol.to_dynamic(answer)),
      )),
    ),
  )
  let secret = case protocol.text(answer, "client_secret") {
    Some(secret) -> dynamic.string(secret)
    None -> term.json_null()
  }
  let method = case protocol.text(answer, "token_endpoint_auth_method") {
    Some(method) -> method
    None ->
      case secret == term.json_null() {
        True -> "none"
        False -> "client_secret_basic"
      }
  }
  use <- bool.guard(
    when: list.any(
      [id, method, ..option.values([protocol.text(answer, "client_secret")])],
      fn(value) { string.code_unit_size(value) > protocol.max_client_bytes },
    ),
    return: Error(Failed(
      "the authorization server registered a client albedo cannot store",
    )),
  )
  let registration =
    dict.from_list([
      #("issuer", dynamic.string(plan.issuer)),
      #("redirectUri", dynamic.string(redirect)),
      #("clientId", dynamic.string(id)),
      #("clientSecret", secret),
      #("authMethod", dynamic.string(method)),
    ])
  use _ <- result.try(
    oauth_store.update(plan.home, plan.store, plan.url, fn(current) {
      dict.insert(current, "registration", protocol.to_dynamic(registration))
    })
    |> result.map_error(Failed),
  )
  Ok(Registered(id, secret, dynamic.string(method)))
}

/// Trades the authorization code for tokens and returns the credential the
/// sign-in stores. An `iss` in the response must be the issuer albedo asked
/// (RFC 9207 section 2.4), and one the server promised must be there.
pub fn exchange(
  plan: Plan,
  grant: oauth.Grant,
  code: String,
  iss: Option(String),
) -> Result(Dict(String, Dynamic), String) {
  answer("could not finish the sign-in", fn() {
    use _ <- result.try(case iss, promised(plan) {
      Some(issuer), _ if issuer == plan.issuer -> Ok(Nil)
      Some(_), _ ->
        Error(Failed("the authorization response came from another issuer"))
      None, True ->
        Error(Failed("the authorization response did not name its issuer"))
      None, False -> Ok(Nil)
    })
    use registered <- result.try(registered(plan, grant.redirect))
    let client =
      dict.from_list([
        #("tokenEndpoint", protocol.field(plan.metadata, "token_endpoint")),
        #("clientId", dynamic.string(registered.id)),
        #("clientSecret", registered.secret),
        #("authMethod", registered.method),
      ])
    let form = [
      #("grant_type", "authorization_code"),
      #("code", code),
      #("redirect_uri", grant.redirect),
      #("code_verifier", grant.verifier),
      #("resource", plan.resource),
    ]
    case protocol.token_request(plan.server, client, form) {
      Tokens(tokens) -> {
        let base =
          client
          |> dict.insert("issuer", dynamic.string(plan.issuer))
          |> dict.insert("resource", dynamic.string(plan.url))
          |> dict.insert("resourceParameter", dynamic.string(plan.resource))
          |> dict.insert("resourceMetadata", plan.metadata_url)
        let requested = case plan.scope {
          Some(scope) -> dynamic.string(scope)
          None -> term.json_null()
        }
        Ok(protocol.with_tokens(base, tokens, requested))
      }
      Unregistered(reason) -> {
        // Dead: the next sign-in registers again. Only the registration
        // this exchange used goes; one a newer sign-in saved stays.
        let drop = without_registration(_, plan.issuer, registered.id)
        use _ <- result.try(
          oauth_store.update(plan.home, plan.store, plan.url, drop)
          |> result.map_error(Failed),
        )
        Error(Failed(reason))
      }
      Refused(reason) | Unasked(reason) | MetadataInvalid(reason) ->
        Error(Failed(reason))
    }
  })
}

/// `record` without its registration when that is the one at `issuer` with
/// client `id`.
fn without_registration(record: Object, issuer: String, id: String) -> Object {
  use <- bool.guard(
    when: registration_of(record) != Ok(#(issuer, id)),
    return: record,
  )
  dict.delete(record, "registration")
}

/// The issuer and client id of the registration `record` keeps.
fn registration_of(record: Object) -> Result(#(String, String), Nil) {
  let field = fn(object, key) {
    option.to_result(protocol.text(object, key), Nil)
  }
  use registration <- result.try(protocol.decode_field(
    record,
    "registration",
    protocol.object_decoder(),
  ))
  use issuer <- result.try(field(registration, "issuer"))
  use id <- result.map(field(registration, "clientId"))
  #(issuer, id)
}

/// The authorization server a sign-in's responses must come from, and
/// whether it promised to say so in each (RFC 9207).
pub fn issuer(plan: Plan) -> oauth.Issuer {
  oauth.Issuer(plan.issuer, promised(plan))
}

fn promised(plan: Plan) -> Bool {
  protocol.decode_field(
    plan.metadata,
    "authorization_response_iss_parameter_supported",
    decode.bool,
  )
  == Ok(True)
}

/// The account a stored credential names: one per server, so a new sign-in
/// replaces the last.
pub fn account(name: String, credential: Dynamic) -> oauth.Account {
  let label =
    decode.run(credential, decode.at(["label"], decode.string))
    |> result.unwrap(name)
  oauth.account("mcp:" <> name, label, "MCP server " <> name, False)
}

/// Creds with this server's signed-in credential in place, keeping the
/// registration an earlier sign-in made, and with the configured client bound
/// to the credential's issuer when it is not bound yet. A credential that did
/// not use the configured client id as it is now, or used it at another
/// issuer than the one it is bound to, is refused. The sign-in service calls
/// it under the settings lock, so the check and the write are one step.
pub fn signed_in(
  creds: Dynamic,
  name: String,
  credential: Dynamic,
) -> Result(Dynamic, String) {
  let invalid = "invalid MCP credential store"
  use document <- result.try(
    decode.run(creds, protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  use servers <- result.try(case dict.get(document, "mcp") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) ->
      decode.run(value, protocol.object_decoder())
      |> result.replace_error(invalid)
  })
  use secrets <- result.try(
    dict.get(servers, name)
    |> result.unwrap(protocol.to_dynamic(dict.new()))
    |> decode.run(protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  let previous =
    dict.get(secrets, "oauth")
    |> result.try(fn(value) {
      decode.run(value, protocol.object_decoder()) |> result.replace_error(Nil)
    })
    |> result.unwrap(dict.new())
  use credential <- result.try(
    decode.run(credential, protocol.object_decoder())
    |> result.replace_error(invalid),
  )
  let kept = dict.take(previous, ["registration"])
  use secrets <- result.try(bind_client(secrets, credential))
  let secrets =
    dict.insert(
      secrets,
      "oauth",
      protocol.to_dynamic(dict.merge(kept, credential)),
    )
  let servers = dict.insert(servers, name, protocol.to_dynamic(secrets))
  Ok(
    dict.insert(document, "mcp", protocol.to_dynamic(servers))
    |> protocol.to_dynamic,
  )
}

/// The secrets with `credential` checked against the configured client id as
/// it is now, under the lock of the write. Without a configured client a
/// sign-in is kept as it is. With one, the sign-in must have used that client
/// id at the issuer it is bound to, and binds it the first time; any other is
/// refused, so a client and the saved credential never name two issuers. The
/// client secret is not compared: the credential keeps the one its sign-in
/// used, and refreshes send that one.
fn bind_client(secrets: Object, credential: Object) -> Result(Object, String) {
  let configured =
    dict.get(secrets, "oauthClient")
    |> result.try(fn(value) {
      decode.run(value, protocol.object_decoder()) |> result.replace_error(Nil)
    })
  case configured |> result.map(fn(client) { #(client, client_id(client)) }) {
    Ok(#(client, Some(id))) ->
      case
        protocol.text(credential, "clientId") == Some(id),
        protocol.text(client, "issuer"),
        protocol.text(credential, "issuer")
      {
        False, _, _ ->
          Error(
            "the configured OAuth client changed while this sign-in ran; sign in again",
          )
        True, None, Some(issuer) -> {
          let client = dict.insert(client, "issuer", dynamic.string(issuer))
          Ok(dict.insert(secrets, "oauthClient", protocol.to_dynamic(client)))
        }
        True, Some(bound), Some(issuer) if bound == issuer -> Ok(secrets)
        True, Some(bound), Some(issuer) ->
          Error(
            "the configured OAuth client was bound to "
            <> bound
            <> " while this sign-in at "
            <> issuer
            <> " ran; sign in again",
          )
        True, _, None ->
          Error("the sign-in did not name its authorization server")
      }
    _ -> Ok(secrets)
  }
}

/// A configured client's id, None when it has none.
fn client_id(client: Object) -> Option(String) {
  case protocol.text(client, "clientId") {
    Some(id) if id != "" -> Some(id)
    _ -> None
  }
}

/// Whether a token response's fields describe a token albedo can send: a
/// bearer token, in any case, or one with no `token_type` at all.
pub fn sendable(tokens: Dict(String, Dynamic)) -> Bool {
  protocol.sendable(tokens)
}

// ---- values -------------------------------------------------------------

/// Runs one entrypoint: a failure's reason, or `generic` for a value albedo
/// could not use or a crash.
fn answer(
  generic: String,
  run: fn() -> Result(a, Failure),
) -> Result(a, String) {
  case albedo_protect.rescue(run) {
    Ok(Ok(value)) -> Ok(value)
    Ok(Error(Failed(reason))) -> Error(reason)
    Ok(Error(Broken)) -> Error(generic)
    Error(crash) -> {
      log.error(
        "MCP OAuth error ("
        <> generic
        <> "): "
        <> atom.to_string(crash.class)
        <> ": "
        <> crash_summary(crash.reason),
      )
      Error(generic)
    }
  }
}

/// A secret-safe summary of an exception reason without formatting match values.
fn crash_summary(reason: Dynamic) -> String {
  let gleam_error = {
    use kind <- decode.field(
      atom.to_dynamic(atom.create("gleam_error")),
      atom.decoder(),
    )
    use module <- decode.optional_field(
      atom.to_dynamic(atom.create("module")),
      "",
      decode.string,
    )
    use function <- decode.optional_field(
      atom.to_dynamic(atom.create("function")),
      "",
      decode.string,
    )
    use line <- decode.optional_field(
      atom.to_dynamic(atom.create("line")),
      0,
      decode.int,
    )
    decode.success(
      atom.to_string(kind)
      <> " in "
      <> module
      <> ":"
      <> function
      <> ":"
      <> int.to_string(line),
    )
  }
  let tag =
    decode.one_of(decode.map(atom.decoder(), atom.to_string), [
      decode.at([0], decode.map(atom.decoder(), atom.to_string)),
    ])
  decode.run(reason, decode.one_of(gleam_error, [tag]))
  |> result.unwrap("unexpected exception")
}
