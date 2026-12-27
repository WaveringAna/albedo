//// Where a sign-in goes, over every answer a server's well-known locations
//// can give: to the authorization server its protected resource metadata
//// names; for a server that publishes none (every location answers 404), as
//// a 2025-03-26 server does not, to the metadata at its origin, else to the
//// default endpoints there; and nowhere when no location holds a usable
//// document and one answered anything but 404, or when the metadata a 401
//// named is not there. A document that fails its check does not end the
//// search. Defects: a fallback that goes around a modern server's metadata,
//// none for a 2025-03-26 server, or a later location never tried. The
//// decision rests on what each fetch returned, so each case is a real
//// discovery against a loopback server, and the cases are every combination
//// of a small set of answers.

import albedo_bytes/ids
import albedo_bytes/term
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/oauth/oauth_targets
import albedo_ext_mcp/oauth/sign_in
import albedo_file
import albedo_http/route
import albedo_model as types
import albedo_ports
import albedo_property
import albedo_protect
import albedo_sdk/network_context
import albedo_sdk/oauth as sdk_oauth
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// What one well-known location answers.
type Answer {
  Missing
  /// 401 Unauthorized, as a server that refuses every request without a
  /// token sends.
  Denied
  /// A 200 page that is not JSON, as a server with a catch-all route sends.
  Page
  Failing
  /// Protected resource metadata naming the authorization server at
  /// `<origin>/as`.
  Resource
  /// A JSON object that names no authorization server.
  Unnamed
  /// Protected resource metadata naming the authorization server at
  /// `<origin>/as` but no `resource`, which RFC 9728 section 2 requires.
  Anonymous
  /// Authorization server metadata for the origin, with its endpoints under
  /// `<origin>/oauth`.
  Metadata
  /// Authorization server metadata for another issuer.
  Stranger
}

/// Where the sign-in went.
type Outcome {
  Named
  OriginMetadata
  Defaults
  Refused
}

pub fn a_sign_in_goes_where_the_well_known_answers_send_it_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use server <- with_server
  let resource_answers = [Missing, Denied, Page, Resource, Unnamed, Anonymous]
  let cases = {
    use path <- list.flat_map(resource_answers)
    use root <- list.flat_map(resource_answers)
    use origin <- list.flat_map([Missing, Failing, Metadata, Stranger])
    use openid <- list.map([Missing, Metadata])
    #(path, root, origin, openid)
  }
  let mismatches =
    list.filter_map(cases, fn(case_) {
      let #(path, root, origin, openid) = case_
      let wanted = expected([path, root], [origin, openid])
      let got =
        sign_in(server, [
          #(resource_path, answer(server, path)),
          #(resource_root, answer(server, root)),
          #(origin_metadata, answer(server, origin)),
          #(origin_openid, answer(server, openid)),
        ])
      case got == wanted {
        True -> Error(Nil)
        False -> Ok(#(case_, wanted, got))
      }
    })
  assert mismatches == []
}

/// Metadata a 401 named is the only place looked: when it is not usable
/// there, the sign-in stops even though the well-known locations hold
/// nothing, which would otherwise send it to the origin.
pub fn named_metadata_that_is_not_there_is_never_fallen_back_from_test() -> Nil {
  use server <- with_server
  let outcomes =
    list.map(
      [Missing, Denied, Page, Failing, Unnamed, Anonymous, Resource],
      fn(named) {
        sign_in_named(server, [#(named_path, answer(server, named))])
      },
    )
  assert outcomes
    == [Refused, Refused, Refused, Refused, Refused, Refused, Named]
}

/// Only a server whose settings pin 2025-03-26 or 2024-11-05 signs in at
/// its origin; for any other, protected resource metadata is required, and
/// the refusal says how to pin an older server's version.
pub fn only_a_pinned_server_signs_in_at_its_origin_test() -> Nil {
  use server <- with_server
  let answers = [#(origin_metadata, answer(server, Metadata))]
  assert sign_in_as(server, None, answers) == Refused
  assert sign_in_as(server, Some("2025-03-26"), answers) == OriginMetadata
  assert sign_in_as(server, Some("2024-11-05"), answers) == OriginMetadata

  use home <- with_home(server, [])
  serve(server, answers)
  assert oauth.discover(home, "web")
    == Error(
      "the server publishes no protected resource metadata; an MCP server older than 2025-06-18 needs its protocol version set to 2025-03-26 in its settings",
    )
}

/// The version a server opens with is its own claim: one that refuses the
/// modern probe with anything but -32022, answers `initialize` as 2025-03-26
/// and then refuses for want of a sign-in gets no sign-in at its origin
/// unless its settings pin that version.
pub fn a_server_that_claims_2025_03_26_needs_the_pin_test() -> Nil {
  use server <- with_server
  let answers = [#(origin_metadata, answer(server, Metadata))]
  let after = fn(pinned) {
    use home <- with_home_at(server, pin(pinned), [])
    serve(server, answers)
    refused(server, home)
    discover(server, home, answers)
  }
  assert after(None) == Refused
  assert after(Some("2025-03-26")) == OriginMetadata
}

/// Opens `web` with a client that signs in through `oauth.auth`, as the
/// daemon's does, and lists its tools, which the server refuses for want of
/// a sign-in.
fn refused(server: Server, home: String) -> Nil {
  let url = server.origin <> "/mcp"
  let auth = Some(oauth.auth(home, "web", url, []))
  let assert Ok(connection) =
    client.start(client.Http(url, [], auth), 5000, process.self())
  let assert Error(client.Unauthorized(_)) =
    client.list(connection, "tools/list", "tools", 5000)
  client.close(connection)
}

/// The default endpoints inherit the server's scheme, so a plain-http
/// server off loopback gets none: discovery reaches them, every location
/// answering 404, and refuses. The fake stands in for `mcp.example` as the
/// HTTP proxy every request goes through.
pub fn a_plain_http_server_off_loopback_gets_no_default_endpoints_test() -> Nil {
  use server <- with_server
  let assert Ok(uri.Uri(port: Some(port), ..)) = uri.parse(server.origin)
  let proxy = route.Proxy(route.HttpConnect, "127.0.0.1", port)
  let remote = Server(..server, origin: "http://mcp.example")
  use home <- with_home_at(remote, pin(Some("2025-03-26")), [])
  serve(server, [])
  let _ = requested(server)
  assert network_context.with_route(proxy, fn() { oauth.discover(home, "web") })
    == Error(
      "the server publishes no authorization server metadata, and albedo signs in at its default endpoints only over https",
    )
  assert list.key_find(requested(server), origin_openid)
    == Ok(Some("2025-03-26"))
}

/// A server URL's query is not part of its origin (2025-03-26
/// basic/authorization, "Authorization Base URL"): a pinned server at
/// `/mcp?tenant=a` signs in at the metadata, else the default endpoints, at
/// its bare origin. Its protected resource metadata is asked for with the
/// query first (RFC 9728 section 3.1).
pub fn a_server_url_query_is_not_part_of_its_origin_test() -> Nil {
  use server <- with_server
  let outcome = fn(answers) {
    let url = server.origin <> "/mcp?tenant=a"
    use home <- with_url_home(url, pin(Some("2025-03-26")), [])
    discover(server, home, answers)
  }
  assert outcome([#(origin_metadata, answer(server, Metadata))])
    == OriginMetadata
  assert outcome([]) == Defaults
  let assert [#(first, _), ..] = requested(server)
  assert first == "/.well-known/oauth-protected-resource/mcp?tenant=a"
}

/// Metadata discovery at a 2025-03-26 server's origin names the server's
/// protocol version (2025-03-26 basic/authorization, "Server Metadata
/// Discovery Headers"); the protected resource metadata requests, made
/// before the version matters, do not.
pub fn origin_metadata_discovery_names_the_protocol_version_test() -> Nil {
  use server <- with_server
  let _ = requested(server)
  let answers = [#(origin_metadata, answer(server, Metadata))]
  assert sign_in_as(server, Some("2024-11-05"), answers) == OriginMetadata
  let requests = requested(server)
  assert list.key_find(requests, origin_metadata) == Ok(Some("2024-11-05"))
  assert list.key_find(requests, resource_root) == Ok(None)
}

/// A metadata request follows at most three redirects, each checked as a
/// URL the server names is (2026-07-28 security best practices, "Validate
/// Redirect Targets"); a registration or token request follows none and
/// fails its step with a constant reason, whether the redirect would resend
/// a POST as a GET (302) or with its body (307). Defects: a sign-in that
/// breaks on a server's http to https or trailing-slash redirect, a POST
/// resent elsewhere, or a redirect to a URL albedo refuses being followed.
pub fn only_a_metadata_request_follows_a_redirect_and_only_a_checked_one_test() -> Nil {
  use server <- with_server
  use elsewhere <- with_server
  let resource = #(resource_path, answer(server, Resource))
  let redirected =
    "the authorization server answered with a redirect, which albedo does not follow"
  let url = server.origin <> "/mcp"
  let expired =
    object([
      #("resource", dynamic.string(url)),
      #("state", dynamic.string("signed_in")),
      #("access", dynamic.string("saved")),
      #("expires", dynamic.int(0)),
      #("refresh", dynamic.string("refresh")),
      #("tokenEndpoint", dynamic.string(server.origin <> "/as/token")),
      #("clientId", dynamic.string("albedo-test")),
    ])
  let as_metadata = "/.well-known/oauth-authorization-server/as"
  let outcomes = {
    use status <- list.flat_map([302, 307])
    let to = fn(path, location) {
      #(
        path,
        json.preprocessed_array([
          json.int(status),
          json.string(""),
          json.object([#("location", json.string(location))]),
        ]),
      )
    }
    let away = fn(path) { to(path, elsewhere.origin <> path) }
    // `hops` redirects, the last to elsewhere's resource metadata.
    let chain = fn(hops) {
      let hop = fn(n) { "/hop" <> int.to_string(n) }
      // hop n redirects to hop n + 1, and the last hop to the metadata.
      let steps =
        list.repeat(Nil, int.max(0, hops - 2))
        |> list.index_map(fn(_, n) {
          to(hop(n + 1), elsewhere.origin <> hop(n + 2))
        })
      serve(elsewhere, [
        #(resource_path, answer(server, Resource)),
        to(hop(hops - 1), elsewhere.origin <> resource_path),
        ..steps
      ])
      case hops {
        1 -> away(resource_path)
        _ -> to(resource_path, elsewhere.origin <> hop(1))
      }
    }
    let cases = [
      // Followed: resource metadata and authorization server metadata.
      fn() {
        sign_in_as(server, None, [chain(1)]) == Named
        && list.key_find(requested(elsewhere), resource_path) != Error(Nil)
      },
      fn() { sign_in_as(server, None, [chain(3)]) == Named },
      fn() {
        serve(elsewhere, [
          #(
            as_metadata,
            json.preprocessed_array([
              json.int(200),
              metadata(server.origin <> "/as", server.origin <> "/as"),
            ]),
          ),
        ])
        sign_in_as(server, None, [resource, away(as_metadata)]) == Named
        && list.key_find(requested(elsewhere), as_metadata) != Error(Nil)
      },
      // Not followed: a fourth redirect, and a target albedo refuses.
      fn() { sign_in_as(server, None, [chain(4)]) == Refused },
      fn() {
        let target = elsewhere.origin <> "/a/%2e%2e" <> resource_path
        let refused = sign_in_as(server, None, [to(resource_path, target)])
        refused == Refused && requested(elsewhere) == []
      },
      fn() {
        let metadata_service = "http://169.254.169.254" <> resource_path
        sign_in_as(server, None, [to(resource_path, metadata_service)])
        == Refused
      },
      // A registration or token request follows none.
      fn() {
        use home <- with_home(server, [])
        serve(server, [resource, away("/as/register")])
        let assert Ok(plan) = oauth.discover(home, "web")
        oauth.authorize(plan, grant()) == Error(redirected)
        && requested(elsewhere) == []
      },
      fn() {
        use home <- with_home(server, unbound_client())
        serve(server, [resource, away("/as/token")])
        let assert Ok(plan) = oauth.discover(home, "web")
        let issuer = Some(server.origin <> "/as")
        oauth.exchange(plan, grant(), "code", issuer) == Error(redirected)
        && requested(elsewhere) == []
      },
      fn() {
        use home <- with_home(server, [#("oauth", expired)])
        serve(server, [away("/as/token")])
        oauth.access(home, "web", url, Some("saved"))
        == Error("could not refresh the sign-in: " <> redirected)
        && requested(elsewhere) == []
      },
    ]
    use run, index <- list.index_map(cases)
    let _ = requested(elsewhere)
    #(status, index, run())
  }
  assert list.filter(outcomes, fn(outcome) { !outcome.2 }) == []
}

/// What a public server names may not lead to a special-purpose address:
/// not the resource metadata its 401 points at, its authorization server,
/// or that server's endpoints, which are refused before any of them is
/// asked; names stay usable. The fake stands in for every host as the HTTP
/// proxy every request goes through, so only the URLs decide.
pub fn a_public_server_names_no_private_address_test() -> Nil {
  use server <- with_server
  let assert Ok(uri.Uri(port: Some(port), ..)) = uri.parse(server.origin)
  let proxy = route.Proxy(route.HttpConnect, "127.0.0.1", port)
  let remote = Server(..server, origin: "http://mcp.example")
  let names = fn(issuer) {
    #(
      resource_path,
      json.preprocessed_array([
        json.int(200),
        json.object([
          #("resource", json.string("http://mcp.example/mcp")),
          #("authorization_servers", json.array([issuer], json.string)),
        ]),
      ]),
    )
  }
  let issued = fn(endpoints) {
    #(
      "/.well-known/oauth-authorization-server/as",
      json.preprocessed_array([
        json.int(200),
        metadata("http://auth.example/as", endpoints),
      ]),
    )
  }
  let outcome = fn(record, answers) {
    use home <- with_home_at(remote, [], record)
    serve(server, answers)
    let _ = requested(server)
    use <- network_context.with_route(proxy)
    let found = case oauth.discover(home, "web") {
      Ok(plan) ->
        oauth.authorize(plan, grant())
        |> result.map(string.starts_with(_, "http://auth.example/as/authorize?"))
      Error(reason) -> Error(reason)
    }
    #(found, list.map(requested(server), fn(seen) { seen.0 }))
  }
  let named =
    object([
      #("resource", dynamic.string("http://mcp.example/mcp")),
      #("state", dynamic.string("needs_sign_in")),
      #("resourceMetadata", dynamic.string("http://10.0.0.1" <> named_path)),
    ])
  let refused = Error(oauth_targets.refusal)
  assert outcome([#("oauth", named)], []) == #(refused, [])
  assert outcome([], [names("http://169.254.169.254/as")])
    == #(refused, [resource_path])
  assert outcome([], [
      names("http://auth.example/as"),
      issued("http://127.0.0.1:1/as"),
    ])
    == #(refused, [resource_path, "/.well-known/oauth-authorization-server/as"])
  let assert #(Ok(True), _) =
    outcome([], [
      names("http://auth.example/as"),
      issued("http://auth.example/as"),
    ])
  Nil
}

/// A configured server URL, or a saved token endpoint, that albedo refuses
/// is refused where it is used, before any request: discovery does not ask
/// the server's well-known locations, and a refresh does not ask the token
/// endpoint.
pub fn a_url_albedo_refuses_is_never_asked_test() -> Nil {
  use server <- with_server
  serve(server, [#(resource_path, answer(server, Resource))])
  let _ = requested(server)
  let discovered = {
    use home <- with_url_home(server.origin <> "/a/../mcp", [], [])
    oauth.discover(home, "web")
  }
  assert discovered == Error(oauth.url_refusal)
  let expired =
    object([
      #("resource", dynamic.string(server.origin <> "/mcp")),
      #("state", dynamic.string("signed_in")),
      #("access", dynamic.string("saved")),
      #("expires", dynamic.int(0)),
      #("refresh", dynamic.string("refresh")),
      #("tokenEndpoint", dynamic.string(server.origin <> "/as/x/../token")),
      #("clientId", dynamic.string("albedo-test")),
    ])
  let refreshed = {
    use home <- with_home(server, [#("oauth", expired)])
    oauth.access(home, "web", server.origin <> "/mcp", Some("saved"))
  }
  let assert Error(_) = refreshed
  assert requested(server) == []
}

/// A sign-in tells the flow which authorization server its browser
/// callbacks must name, so one from another is never acted on.
pub fn a_sign_in_names_its_issuer_to_the_flow_test() -> Nil {
  use server <- with_server
  use home <- with_home(server, [])
  serve(server, [#(resource_path, answer(server, Resource))])
  let assert Some(Ok(sdk_oauth.Resolved(login:, ..))) =
    sign_in.resolve(home, "mcp:web")
  assert login.issuer == Some(sdk_oauth.Issuer(server.origin <> "/as", False))
}

/// A code refused with `invalid_client` says the client albedo registered
/// is gone: its registration goes, so the next sign-in registers again
/// instead of offering the dead client forever.
pub fn an_unknown_client_is_registered_again_test() -> Nil {
  use server <- with_server
  use home <- with_home(server, [])
  let refused =
    json.preprocessed_array([
      json.int(401),
      json.object([#("error", json.string("invalid_client"))]),
    ])
  serve(server, [
    #(resource_path, answer(server, Resource)),
    #("/as/token", refused),
  ])
  let _ = requested(server)
  let assert Ok(plan) = oauth.discover(home, "web")
  let assert Ok(_) = oauth.authorize(plan, grant())
  let assert Error(_) =
    oauth.exchange(plan, grant(), "code", Some(server.origin <> "/as"))
  let assert Ok(_) = oauth.authorize(plan, grant())
  let registered =
    list.filter(requested(server), fn(seen) { seen.0 == "/as/register" })
  assert list.length(registered) == 2
}

/// An exchange answered `invalid_client` drops only the registration it
/// used: one a newer sign-in saved while it was in flight stays, and so
/// does a saved registration when the exchange used a configured client.
pub fn an_unknown_client_drops_only_its_own_registration_test() -> Nil {
  use server <- with_server
  let refused =
    json.preprocessed_array([
      json.int(401),
      json.object([#("error", json.string("invalid_client"))]),
    ])
  let record = fn(id) {
    #(
      "oauth",
      object([
        #("resource", dynamic.string(server.origin <> "/mcp")),
        #("state", dynamic.string("needs_sign_in")),
        #(
          "registration",
          object([
            #("issuer", dynamic.string(server.origin <> "/as")),
            #("redirectUri", dynamic.string("http://127.0.0.1:1/callback")),
            #("clientId", dynamic.string(id)),
            #("clientSecret", term.json_null()),
            #("authMethod", dynamic.string("none")),
          ]),
        ),
      ]),
    )
  }
  let registration = fn(home) {
    let assert Ok(bytes) =
      albedo_file.read(albedo_file.join(home, "creds.json"))
    let path = ["mcp", "web", "oauth", "registration", "clientId"]
    json.parse_bits(bytes, decode.at(path, decode.string))
    |> result.replace_error(Nil)
  }
  let issuer = Some(server.origin <> "/as")
  // The token endpoint saves a newer sign-in's registration as it answers.
  let newer = {
    use home <- with_home(server, [])
    let creds =
      object([#("mcp", object([#("web", object([record("newer")]))]))])
      |> types.encode_value
      |> json.to_string
    serve(server, [
      #(resource_path, answer(server, Resource)),
      #(
        "/as/token",
        json.preprocessed_array([
          json.int(401),
          json.object([#("error", json.string("invalid_client"))]),
          json.object([]),
          json.object([
            #(albedo_file.join(home, "creds.json"), json.string(creds)),
          ]),
        ]),
      ),
    ])
    let assert Ok(plan) = oauth.discover(home, "web")
    let assert Ok(_) = oauth.authorize(plan, grant())
    let assert Error(_) = oauth.exchange(plan, grant(), "code", issuer)
    registration(home)
  }
  let configured = {
    serve(server, [
      #(resource_path, answer(server, Resource)),
      #("/as/token", refused),
    ])
    use home <- with_home(server, [record("kept"), ..unbound_client()])
    let assert Ok(plan) = oauth.discover(home, "web")
    let assert Error(_) = oauth.exchange(plan, grant(), "code", issuer)
    registration(home)
  }
  assert newer == Ok("newer")
  assert configured == Ok("kept")
}

/// An authorization endpoint that already carries a parameter albedo sets
/// could override it where a server takes the first of repeated ones
/// (OAuth 2.1 section 3.1, "MUST NOT be included more than once"), so its
/// metadata is not used; any other query stays on the endpoint. An issuer
/// with a query is not one (RFC 8414 section 2).
pub fn authorization_metadata_names_no_parameter_albedo_sets_test() -> Nil {
  use server <- with_server
  let resource = #(resource_path, answer(server, Resource))
  let as_path = "/.well-known/oauth-authorization-server/as"
  let issuer = server.origin <> "/as"
  let at = fn(issuer, query) {
    json.preprocessed_array([
      json.int(200),
      json.object([
        #("issuer", json.string(issuer)),
        #(
          "authorization_endpoint",
          json.string(server.origin <> "/as/authorize?" <> query),
        ),
        #("token_endpoint", json.string(server.origin <> "/as/token")),
        #("registration_endpoint", json.string(server.origin <> "/as/register")),
        #("code_challenge_methods_supported", json.array(["S256"], json.string)),
      ]),
    ])
  }
  let outcome = fn(query) {
    sign_in_as(server, None, [resource, #(as_path, at(issuer, query))])
  }
  let refused =
    [
      "response_type=token", "client_id=attacker",
      "redirect_uri=https%3A%2F%2Fevil.example%2Fcb", "state=x",
      "code_challenge=x", "code_challenge_method=plain", "resource=x",
      "scope=admin", "tenant=a&Client_ID=attacker",
    ]
    |> list.filter(fn(query) { outcome(query) != Refused })
  assert refused == []
  assert outcome("tenant=a") == Named
  let queried = server.origin <> "/as?x=1"
  let names_queried = #(
    resource_path,
    json.preprocessed_array([
      json.int(200),
      json.object([
        #("resource", json.string(server.origin <> "/mcp")),
        #("authorization_servers", json.array([queried], json.string)),
      ]),
    ]),
  )
  assert sign_in_as(server, None, [
      names_queried,
      #(as_path, at(queried, "a=b")),
    ])
    == Refused
}

/// An authorization server cannot have a sign-in keep more than a real one
/// sends: an issuer URL past 2 KiB is refused at discovery, a registration
/// whose client id passes 4 KiB and a token past 64 KiB end the sign-in
/// with a constant reason and store nothing, and of a resource's
/// `scopes_supported` only the scope tokens a challenge's are kept to are
/// asked for and stored.
pub fn a_sign_in_keeps_no_oversized_value_test() -> Nil {
  use server <- with_server
  let resource = #(resource_path, answer(server, Resource))
  let long = server.origin <> "/as" <> string.repeat("/a", 1100)
  let names_long = #(
    resource_path,
    json.preprocessed_array([
      json.int(200),
      json.object([
        #("resource", json.string(server.origin <> "/mcp")),
        #("authorization_servers", json.array([long], json.string)),
      ]),
    ]),
  )
  let long_metadata = #(
    "/.well-known/oauth-authorization-server/as" <> string.repeat("/a", 1100),
    json.preprocessed_array([
      json.int(200),
      metadata(long, server.origin <> "/as"),
    ]),
  )
  assert sign_in_as(server, None, [names_long, long_metadata]) == Refused
  {
    use home <- with_home(server, [])
    let registered =
      json.object([#("client_id", json.string(string.repeat("c", 5000)))])
    serve(server, [
      resource,
      #("/as/register", json.preprocessed_array([json.int(201), registered])),
    ])
    let assert Ok(plan) = oauth.discover(home, "web")
    assert oauth.authorize(plan, grant())
      == Error(
        "the authorization server registered a client albedo cannot store",
      )
  }
  {
    use home <- with_home(server, unbound_client())
    let scopes = list.repeat(string.repeat("s", 100), 2000)
    let many = #(
      resource_path,
      json.preprocessed_array([
        json.int(200),
        json.object([
          #("resource", json.string(server.origin <> "/mcp")),
          #(
            "authorization_servers",
            json.array([server.origin <> "/as"], json.string),
          ),
          #("scopes_supported", json.array(scopes, json.string)),
        ]),
      ]),
    )
    serve(server, [many])
    let assert Ok(plan) = oauth.discover(home, "web")
    let assert Ok(credential) =
      oauth.exchange(plan, grant(), "code", Some(server.origin <> "/as"))
    let assert Ok(scope) = dict.get(credential, "scope")
    let assert Ok(scope) = decode.run(scope, decode.string)
    assert string.length(scope) <= 64 * 257
  }
  use home <- with_home(server, unbound_client())
  let tokens =
    json.object([
      #("access_token", json.string(string.repeat("t", 70_000))),
      #("token_type", json.string("Bearer")),
    ])
  serve(server, [
    resource,
    #("/as/token", json.preprocessed_array([json.int(200), tokens])),
  ])
  let assert Ok(plan) = oauth.discover(home, "web")
  assert oauth.exchange(plan, grant(), "code", None)
    == Error("the authorization server issued a token albedo cannot store")
}

/// Each GET and POST the server answered since the last ask, by path, with
/// the protocol version it named.
fn requested(server: Server) -> List(#(String, Option(String))) {
  albedo_ports.command(server.port, <<"\"seen\"\n":utf8>>)
  let request = {
    use path <- decode.field(0, decode.string)
    use version <- decode.field(1, decode.optional(decode.string))
    decode.success(#(path, version))
  }
  let assert Ok(requests) =
    json.parse(read_line(server.port), decode.list(request))
  requests
}

/// A configured client is bound to the authorization server it first signs
/// in at (2026-07-28 client-registration, "Authorization Server Binding").
/// Once bound, a server whose resource metadata names another one is refused
/// before the client is offered there, and so is a sign-in that discovered
/// the other one before the binding and would offer the client there after.
pub fn a_bound_client_is_offered_only_to_its_authorization_server_test() -> Nil {
  use server <- with_server
  let unbound = unbound_client()
  use home <- with_home(server, unbound)
  let trusted = server.origin <> "/as"
  let other = server.origin <> "/other"
  let names = names_issuer(server, _)

  names(trusted)
  let assert Ok(plan) = oauth.discover(home, "web")
  let assert Ok(url) = oauth.authorize(plan, grant())
  assert string.contains(url, "client_id=configured")
  let assert Ok(credential) =
    oauth.exchange(plan, grant(), "code", Some(trusted))
  keep(home, credential)

  names(other)
  assert oauth.discover(home, "web")
    == Error(
      "the configured OAuth client belongs to "
      <> trusted
      <> ", but this server now signs in at "
      <> other
      <> "; update or remove the client",
    )

  write_secrets(home, unbound)
  let assert Ok(late) = oauth.discover(home, "web")
  write_secrets(home, [
    #(
      "oauthClient",
      object([
        #("clientId", dynamic.string("changed")),
        #("clientSecret", dynamic.string("secret")),
      ]),
    ),
  ])
  let assert Error(_) = oauth.authorize(late, grant())
  write_secrets(home, unbound)
  keep(home, credential)
  let assert Error(_) = oauth.authorize(late, grant())
  let assert Error(_) = oauth.exchange(late, grant(), "code", Some(other))
  Nil
}

/// Stores a finished sign-in's credential as the sign-in service does.
fn keep(home: String, credential: dict.Dict(String, Dynamic)) -> Nil {
  let assert Ok(bytes) = albedo_file.read(albedo_file.join(home, "creds.json"))
  let assert Ok(creds) = json.parse_bits(bytes, decode.dynamic)
  let assert Ok(creds) =
    oauth.signed_in(creds, "web", object(dict.to_list(credential)))
  write(home, "creds.json", creds)
}

/// The model: usable resource metadata at either location wins; otherwise
/// any answer but 404 stops the sign-in; with every location at 404, the
/// origin's metadata at either of its locations, else, when those answer
/// 404 too, its default endpoints.
fn expected(resource: List(Answer), origin: List(Answer)) -> Outcome {
  case list.contains(resource, Resource), list.all(resource, missing) {
    True, _ -> Named
    False, False -> Refused
    False, True ->
      case list.contains(origin, Metadata), list.all(origin, missing) {
        True, _ -> OriginMetadata
        False, True -> Defaults
        False, False -> Refused
      }
  }
}

fn missing(answer: Answer) -> Bool {
  answer == Missing
}

const resource_path = "/.well-known/oauth-protected-resource/mcp"

const resource_root = "/.well-known/oauth-protected-resource"

const origin_metadata = "/.well-known/oauth-authorization-server"

const origin_openid = "/.well-known/openid-configuration"

const named_path = "/named-resource"

type Server {
  Server(port: Port, origin: String)
}

/// The JSON `[status, body]` the server sends for `answer`; a string body
/// goes out as an HTML page.
fn answer(server: Server, answer: Answer) -> Json {
  let origin = server.origin
  let #(status, body) = case answer {
    Missing -> #(404, json.string("not found"))
    Denied -> #(401, json.string("unauthorized"))
    Page -> #(200, json.string("<html>sign in</html>"))
    Failing -> #(500, json.string("unavailable"))
    Resource -> #(
      200,
      json.object([
        #("resource", json.string(origin <> "/mcp")),
        #("authorization_servers", json.array([origin <> "/as"], json.string)),
      ]),
    )
    Unnamed -> #(
      200,
      json.object([#("resource", json.string(origin <> "/mcp"))]),
    )
    Anonymous -> #(
      200,
      json.object([
        #("authorization_servers", json.array([origin <> "/as"], json.string)),
      ]),
    )
    Metadata -> #(200, metadata(origin, origin <> "/oauth"))
    Stranger -> #(200, metadata("https://stranger.example", origin <> "/oauth"))
  }
  json.preprocessed_array([json.int(status), body])
}

fn metadata(issuer: String, endpoints: String) -> Json {
  json.object([
    #("issuer", json.string(issuer)),
    #("authorization_endpoint", json.string(endpoints <> "/authorize")),
    #("token_endpoint", json.string(endpoints <> "/token")),
    #("registration_endpoint", json.string(endpoints <> "/register")),
    #("code_challenge_methods_supported", json.array(["S256"], json.string)),
  ])
}

/// A sign-in to a server whose settings pin 2025-03-26.
fn sign_in(server: Server, answers: List(#(String, Json))) -> Outcome {
  sign_in_as(server, Some("2025-03-26"), answers)
}

/// A sign-in to a server whose settings pin `pinned`.
fn sign_in_as(
  server: Server,
  pinned: Option(String),
  answers: List(#(String, Json)),
) -> Outcome {
  use home <- with_home_at(server, pin(pinned), [])
  discover(server, home, answers)
}

pub fn a_sign_in_for_a_moved_server_binds_nothing_test() -> Nil {
  use server <- with_server
  use home <- with_home(server, unbound_client())
  names_issuer(server, server.origin <> "/as")
  let assert Ok(plan) = oauth.discover(home, "web")
  let moved =
    object([
      #("type", dynamic.string("http")),
      #("url", dynamic.string(server.origin <> "/moved")),
    ])
  write(
    home,
    "extensions.json",
    object([#("mcp", object([#("servers", object([#("web", moved)]))]))]),
  )
  let refusal =
    "MCP server configuration changed; reload before updating its sign-in"
  assert oauth.authorize(plan, grant()) == Error(refusal)
  assert oauth.exchange(plan, grant(), "code", None) == Error(refusal)
}

/// Adding a configured client after discovery must not silently fall back to
/// Dynamic Client Registration at the old authorization server.
pub fn a_client_added_after_discovery_is_not_registered_test() -> Nil {
  use server <- with_server
  use home <- with_home(server, [])
  names_issuer(server, server.origin <> "/as")
  let assert Ok(plan) = oauth.discover(home, "web")
  write_secrets(home, [
    #(
      "oauthClient",
      object([
        #("clientId", dynamic.string("configured")),
        #("clientSecret", dynamic.string("secret")),
      ]),
    ),
  ])
  let assert Error(_) = oauth.authorize(plan, grant())
  Nil
}

/// A configured client bound to no authorization server yet.
fn unbound_client() -> List(#(String, Dynamic)) {
  [
    #(
      "oauthClient",
      object([
        #("clientId", dynamic.string("configured")),
        #("clientSecret", dynamic.string("secret")),
      ]),
    ),
  ]
}

/// Has the server publish resource metadata naming `issuer`, and metadata
/// for the authorization server at `<origin>/other`.
fn names_issuer(server: Server, issuer: String) -> Nil {
  let other = server.origin <> "/other"
  serve(server, [
    #(
      resource_path,
      json.preprocessed_array([
        json.int(200),
        json.object([
          #("resource", json.string(server.origin <> "/mcp")),
          #("authorization_servers", json.array([issuer], json.string)),
        ]),
      ]),
    ),
    #(
      "/.well-known/oauth-authorization-server/other",
      json.preprocessed_array([json.int(200), metadata(other, other)]),
    ),
  ])
}

/// The settings entry that pins `pinned`, if any.
/// A sign-in that started before the server's settings moved it to another
/// URL can neither authorize nor finish, so it never binds the configured
/// client: like every write of a sign-in, it needs the server still
/// configured at the sign-in's URL.
fn pin(pinned: Option(String)) -> List(#(String, Dynamic)) {
  case pinned {
    Some(version) -> [#("protocolVersion", dynamic.string(version))]
    None -> []
  }
}

fn sign_in_named(server: Server, answers: List(#(String, Json))) -> Outcome {
  let record =
    object([
      #("resource", dynamic.string(server.origin <> "/mcp")),
      #("state", dynamic.string("needs_sign_in")),
      #("resourceMetadata", dynamic.string(server.origin <> named_path)),
    ])
  let pinned = [#("protocolVersion", dynamic.string("2025-03-26"))]
  use home <- with_home_at(server, pinned, [#("oauth", record)])
  discover(server, home, answers)
}

/// Discovers `web` with the server answering `answers`, and when that finds
/// an authorization server, starts the sign-in there.
fn discover(
  server: Server,
  home: String,
  answers: List(#(String, Json)),
) -> Outcome {
  serve(server, answers)
  case oauth.discover(home, "web") {
    Error(_) -> Refused
    Ok(plan) -> {
      let assert Ok(url) = oauth.authorize(plan, grant())
      reached(server.origin, url)
    }
  }
}

/// Has the server answer `answers` and every other path with 404, while it
/// always publishes metadata for the authorization server at `<origin>/as`.
fn serve(server: Server, answers: List(#(String, Json))) -> Nil {
  let named_server = #(
    "/.well-known/oauth-authorization-server/as",
    json.preprocessed_array([
      json.int(200),
      metadata(server.origin <> "/as", server.origin <> "/as"),
    ]),
  )
  let table = json.object([named_server, ..answers]) |> json.to_string
  albedo_ports.command(server.port, <<table:utf8, "\n">>)
  let assert "ok" = read_line(server.port)
  Nil
}

fn grant() -> sdk_oauth.Grant {
  sdk_oauth.Grant(
    redirect: "http://127.0.0.1:1/callback",
    state: "state",
    verifier: "verifier",
    challenge: "challenge",
    issuer: None,
  )
}

fn reached(origin: String, url: String) -> Outcome {
  let at = fn(path) { string.starts_with(url, origin <> path <> "?") }
  case at("/as/authorize"), at("/oauth/authorize"), at("/authorize") {
    True, _, _ -> Named
    _, True, _ -> OriginMetadata
    _, _, True -> Defaults
    _, _, _ -> panic as { "the sign-in went to " <> url }
  }
}

/// A home naming `web` at the server's `/mcp`, with `secrets` as its saved
/// secrets when there are any.
fn with_home(
  server: Server,
  secrets: List(#(String, Dynamic)),
  body: fn(String) -> a,
) -> a {
  with_home_at(server, [], secrets, body)
}

/// `with_home` with `entry` added to the server's settings.
fn with_home_at(
  server: Server,
  entry: List(#(String, Dynamic)),
  secrets: List(#(String, Dynamic)),
  body: fn(String) -> a,
) -> a {
  with_url_home(server.origin <> "/mcp", entry, secrets, body)
}

/// `with_home_at` naming `web` at `url`.
fn with_url_home(
  url: String,
  entry: List(#(String, Dynamic)),
  secrets: List(#(String, Dynamic)),
  body: fn(String) -> a,
) -> a {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home = albedo_file.join(tmp, "mcp_oauth_discovery_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let server_entry =
    object([
      #("type", dynamic.string("http")),
      #("url", dynamic.string(url)),
      ..entry
    ])
  write(
    home,
    "extensions.json",
    object([#("mcp", object([#("servers", object([#("web", server_entry)]))]))]),
  )
  case secrets {
    [] -> Nil
    _ -> write_secrets(home, secrets)
  }
  albedo_protect.finally(fn() { body(home) }, fn() {
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

fn write_secrets(home: String, secrets: List(#(String, Dynamic))) -> Nil {
  write(
    home,
    "creds.json",
    object([#("mcp", object([#("web", object(secrets))]))]),
  )
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn write(home: String, name: String, document: Dynamic) -> Nil {
  let text = types.encode_value(document) |> json.to_string
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, name),
      bit_array.from_string(text),
    )
  Nil
}

fn with_server(body: fn(Server) -> a) -> a {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "-c", script()]),
      albedo_ports.Line(65_536),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(origin) = json.parse(read_line(port), decode.string)
  albedo_protect.finally(fn() { body(Server(port, origin)) }, fn() {
    albedo_ports.close(port)
  })
}

fn read_line(port: Port) -> String {
  case albedo_ports.next(port, 20_000) {
    Ok(albedo_ports.LineData(bytes, True)) -> {
      let assert Ok(text) = bit_array.to_string(bytes)
      text
    }
    other ->
      panic as { "the fake server did not answer: " <> string.inspect(other) }
  }
}

/// An HTTP server that prints its origin, answers each GET and POST from
/// the table the last line on stdin set (a path to `[status, body]` or
/// `[status, body, headers]`), else a GET with 404, registers a client for
/// a POST to a path ending in `/register` and hands out a token for a POST
/// to one ending in `/token`, and acknowledges each table with "ok". The
/// line "seen" asks for the path and `MCP-Protocol-Version` of every GET
/// and POST since the last ask.
/// POSTs to `/mcp` meet an MCP server that refuses the 2026-07-28 probe with
/// a plain 400, opens with `initialize` as 2025-03-26 and refuses every
/// request after that with 401; GETs there answer 405. A CONNECT is answered
/// with 200 and its tunnel served the same way, so the server stands in for
/// any host as an HTTP proxy.
fn script() -> String {
  [
    "import json, sys, threading",
    "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer",
    "answers = {}",
    "seen = []",
    "class Handler(BaseHTTPRequestHandler):",
    "    def log_message(self, *args):",
    "        pass",
    "    def send(self, status, body, headers={}, writes={}):",
    "        for path, text in writes.items():",
    "            with open(path, 'w') as f:",
    "                f.write(text)",
    "        text = isinstance(body, str)",
    "        data = body.encode() if text else json.dumps(body).encode()",
    "        self.send_response(status)",
    "        self.send_header('content-type', 'text/html' if text else 'application/json')",
    "        self.send_header('content-length', str(len(data)))",
    "        for name, value in headers.items():",
    "            self.send_header(name, value)",
    "        self.end_headers()",
    "        self.wfile.write(data)",
    "    def refuse(self):",
    "        self.send_response(401)",
    "        self.send_header('www-authenticate', 'Bearer')",
    "        self.send_header('content-length', '0')",
    "        self.end_headers()",
    "    def mcp(self, message):",
    "        method = message.get('method')",
    "        if 'id' not in message:",
    "            return self.send(202, '')",
    "        if method == 'server/discover':",
    "            return self.send(400, 'bad request')",
    "        if method != 'initialize':",
    "            return self.refuse()",
    "        result = {'protocolVersion': '2025-03-26', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'fake', 'version': '1'}}",
    "        self.send(200, {'jsonrpc': '2.0', 'id': message['id'], 'result': result})",
    "    def do_CONNECT(self):",
    "        self.send_response(200)",
    "        self.end_headers()",
    "        self.close_connection = False",
    "    def do_GET(self):",
    "        if self.path == '/mcp':",
    "            return self.send(405, '')",
    "        seen.append([self.path, self.headers.get('mcp-protocol-version')])",
    "        self.send(*answers.get(self.path, [404, 'not found']))",
    "    def do_POST(self):",
    "        body = self.rfile.read(int(self.headers.get('content-length') or 0))",
    "        if self.path == '/mcp':",
    "            return self.mcp(json.loads(body))",
    "        seen.append([self.path, self.headers.get('mcp-protocol-version')])",
    "        if self.path in answers:",
    "            self.send(*answers[self.path])",
    "        elif self.path.endswith('/register'):",
    "            self.send(201, {'client_id': 'albedo-test'})",
    "        elif self.path.endswith('/token'):",
    "            self.send(200, {'access_token': 'token', 'token_type': 'Bearer'})",
    "        else:",
    "            self.send(404, 'not found')",
    "server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)",
    "threading.Thread(target=server.serve_forever, daemon=True).start()",
    "print(json.dumps('http://127.0.0.1:%d' % server.server_address[1]), flush=True)",
    "for line in sys.stdin:",
    "    command = json.loads(line)",
    "    if command == 'seen':",
    "        print(json.dumps(seen), flush=True)",
    "        seen.clear()",
    "    else:",
    "        answers = command",
    "        print('ok', flush=True)",
  ]
  |> string.join("\n")
}

/// A scheme is case-insensitive (RFC 3986 section 3.1): a server configured
/// as `HTTP://...` signs in like one configured in lowercase, through every
/// request its sign-in makes.
pub fn a_server_url_with_an_upper_case_scheme_signs_in_test() -> Nil {
  use server <- with_server
  let assert "http://" <> rest = server.origin
  serve(server, [#(resource_path, answer(server, Resource))])
  use home <- with_url_home("HTTP://" <> rest <> "/mcp", [], [])
  let assert Ok(plan) = oauth.discover(home, "web")
  let assert Ok(_) = oauth.authorize(plan, grant())
  Nil
}
