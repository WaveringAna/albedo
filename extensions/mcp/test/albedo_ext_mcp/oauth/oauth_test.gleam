//// OAuth token selection and credential-store boundaries: only bearer tokens are
//// sent, `signed_in` keeps prior client registration, binds a configured
//// client to its first issuer, never moves a bound one and keeps only
//// sign-ins that used the client id as it is now, and rejects malformed
//// credential stores instead of panicking, and `access` neither uses nor,
//// after a refresh, stores a sign-in from another issuer than the bound one
//// and rejects malformed refresh/client metadata with typed errors.

import albedo_bytes/ids
import albedo_bytes/scalars
import albedo_bytes/term
import albedo_clock
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/oauth/oauth_discovery
import albedo_ext_mcp/oauth/oauth_targets
import albedo_ext_mcp/oauth/sign_in
import albedo_ext_mcp/servers/servers
import albedo_file
import albedo_model as types
import albedo_ports
import albedo_property
import albedo_protect
import albedo_sdk/credentials
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck

fn tokens(token_type: List(Dynamic)) -> dict.Dict(String, Dynamic) {
  let fields = [#("access_token", dynamic.string("token"))]
  case token_type {
    [] -> dict.from_list(fields)
    [kind, ..] -> dict.from_list([#("token_type", kind), ..fields])
  }
}

fn obj(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn non_object_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("bad")), [
    qcheck.return(dynamic.int(42)),
    qcheck.return(dynamic.bool(True)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.string("x")])),
  ])
}

fn non_string_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.int(42)), [
    qcheck.return(dynamic.bool(False)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.string("x")])),
    qcheck.return(obj([#("nested", dynamic.string("v"))])),
  ])
}

fn with_temp_home(name: String, body: fn(String) -> Nil) -> Nil {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let dir =
    albedo_file.join(tmp, "mcp_oauth_" <> name <> "_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(dir)
  albedo_protect.finally(fn() { body(dir) }, fn() {
    let _ = albedo_file.delete_tree(dir)
    Nil
  })
}

fn write_creds(home: String, document: Dynamic) -> Nil {
  write_text(home, "creds.json", types.encode_value(document) |> json.to_string)
}

fn write_extensions(home: String, document: Dynamic) -> Nil {
  write_text(
    home,
    "extensions.json",
    types.encode_value(document) |> json.to_string,
  )
}

fn write_text(home: String, file: String, text: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, file),
      bit_array.from_string(text),
    )
  Nil
}

pub fn discover_refuses_servers_with_oauth_disabled_test() -> Nil {
  use home <- with_temp_home("oauth_disabled")
  write_extensions(
    home,
    obj([
      #(
        "mcp",
        obj([
          #(
            "servers",
            obj([
              #(
                "web",
                obj([
                  #("type", dynamic.string("http")),
                  #("url", dynamic.string("https://mcp.example/mcp")),
                  #("oauth", dynamic.bool(False)),
                ]),
              ),
              #(
                "local",
                obj([
                  #("type", dynamic.string("stdio")),
                  #("command", dynamic.string("mcp-server")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ]),
  )
  assert oauth.discover(home, "web")
    == Error("OAuth sign-in is disabled for this server")
  assert oauth.discover(home, "local") == Error("only HTTP MCP servers sign in")
}

pub fn stale_challenge_does_not_replace_changed_server_sign_in_test() -> Nil {
  use home <- with_temp_home("stale_challenge")
  write_text(
    home,
    "creds.json",
    "{\"mcp\":{\"docs\":{\"oauth\":{\"resource\":\"https://old.example/mcp\",\"state\":\"signed_in\",\"access\":\"old-token\"}}}}",
  )
  write_text(
    home,
    "extensions.json",
    "{\"mcp\":{\"servers\":{\"docs\":{\"type\":\"http\",\"url\":\"https://new.example/mcp\"}}}}",
  )

  let client.Auth(token: _, challenged:) =
    oauth.auth(home, "docs", "https://old.example/mcp", [])
  assert challenged(401, "Bearer")
    == "MCP server configuration changed; reload before updating its sign-in"
  assert oauth.access(home, "docs", "https://old.example/mcp", None)
    == Ok(Some("old-token"))
}

pub fn candidate_challenge_records_sign_in_before_server_is_saved_test() -> Nil {
  use home <- with_temp_home("candidate_challenge")
  let client.Auth(token: _, challenged:) =
    oauth.candidate_auth(home, "web", "https://new.example/mcp", [])
  assert challenged(401, "Bearer") == "the server asks you to sign in"
  assert oauth.access(home, "web", "https://new.example/mcp", None)
    == Error("the server asks you to sign in")
}

/// The 2025-03-26 default endpoints are used over https, and over plain http
/// only at a loopback address written in its plain form: an octet with a
/// leading zero, which some resolvers read as octal, is refused.
pub fn default_endpoints_need_https_or_loopback_test() -> Nil {
  list.each(
    [
      "https://mcp.example/mcp", "HTTPS://mcp.example/mcp",
      "http://127.0.0.1:8080/mcp", "http://127.9.0.1/mcp",
      "HTTP://127.0.0.1/mcp", "http://localhost:1/mcp", "http://LOCALHOST/mcp",
      "http://[::1]:8080/mcp",
    ],
    fn(url) {
      assert oauth_discovery.default_endpoints_allowed(url)
    },
  )
  list.each(
    [
      "http://mcp.example/mcp", "http://10.0.0.1/mcp", "http://0.0.0.0/mcp",
      "http://127.example.com/mcp", "http://127.0.0.256/mcp", "http://[::2]/mcp",
      "ftp://127.0.0.1/mcp", "not a url", "http://127.00.0.1/mcp",
      "http://127.0.0.010/mcp",
    ],
    fn(url) {
      assert !oauth_discovery.default_endpoints_allowed(url)
    },
  )
}

pub fn only_bearer_tokens_are_sent_test() -> Nil {
  assert oauth.sendable(tokens([]))
  list.each(["bearer", "Bearer", "BEARER"], fn(kind) {
    assert oauth.sendable(tokens([dynamic.string(kind)]))
  })
  list.each(
    [
      dynamic.string("mac"),
      dynamic.string("DPoP"),
      dynamic.string(""),
      dynamic.int(42),
      dynamic.nil(),
      dynamic.list([dynamic.string("bearer")]),
    ],
    fn(kind) {
      assert !oauth.sendable(tokens([kind]))
    },
  )
}

pub fn signed_in_and_keep_preserve_registration_and_reject_malformed_stores_test() -> Nil {
  let registration = obj([#("client_id", dynamic.string("cid-1"))])
  let prior_oauth =
    obj([
      #("registration", registration),
      #("challengeScope", dynamic.string("read write")),
      #("access", dynamic.string("old-token")),
    ])
  let creds =
    obj([
      #("other", dynamic.string("kept")),
      #(
        "mcp",
        obj([
          #(
            "docs",
            obj([
              #("bearerToken", dynamic.string("static")),
              #("oauth", prior_oauth),
            ]),
          ),
          #("other_server", obj([#("bearerToken", dynamic.string("x"))])),
        ]),
      ),
    ])
  let credential =
    obj([
      #("access", dynamic.string("new-token")),
      #("state", dynamic.string("signed_in")),
    ])
  let assert Ok(updated) = oauth.signed_in(creds, "docs", credential)
  let assert Ok(kept_reg) =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "registration"], decode.dynamic),
    )
  assert kept_reg == registration
  // The challenge the sign-in answered is spent; the granted scope stays.
  let assert Error(_) =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "challengeScope"], decode.dynamic),
    )
  let assert Ok("new-token") =
    decode.run(
      updated,
      decode.at(["mcp", "docs", "oauth", "access"], decode.string),
    )
  let assert Ok("kept") =
    decode.run(updated, decode.at(["other"], decode.string))
  let assert Ok("x") =
    decode.run(
      updated,
      decode.at(["mcp", "other_server", "bearerToken"], decode.string),
    )
  assert sign_in.keep(creds, "mcp:docs", credential) == Ok(updated)
  assert sign_in.keep(creds, "other:provider", credential) == Ok(creds)

  use bad <- albedo_property.run(20, non_object_generator())
  assert oauth.signed_in(bad, "docs", credential)
    == Error("invalid MCP credential store")
  assert oauth.signed_in(obj([#("mcp", bad)]), "docs", credential)
    == Error("invalid MCP credential store")
  assert oauth.signed_in(
      obj([#("mcp", obj([#("docs", bad)]))]),
      "docs",
      credential,
    )
    == Error("invalid MCP credential store")
  assert oauth.signed_in(creds, "docs", bad)
    == Error("invalid MCP credential store")
  assert sign_in.keep(bad, "mcp:docs", credential)
    == Error("invalid MCP credential store")
}

/// Every configured client a sign-in can meet, against a model: the first
/// sign-in it completes binds it to that sign-in's issuer, a credential from
/// it at another issuer once it is bound is refused and stored nowhere, so is
/// one that did not use it (the client changed, or was added, while the
/// sign-in ran), a sign-in with no client configured is kept as it is, and
/// the binding never changes the server's fingerprint, so its saved
/// catalogue stays trusted.
pub fn a_sign_in_binds_only_an_unbound_configured_client_test() -> Nil {
  let issuers = ["https://one.example", "https://two.example"]
  let clients = [
    None,
    ..{
      use id <- list.flat_map(["a", "b"])
      use issuer <- list.map([None, ..list.map(issuers, Some)])
      Some(#(id, issuer))
    }
  ]
  let config =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  use client <- list.each(clients)
  use id <- list.each(["a", "b"])
  use issuer <- list.each(issuers)
  let before = server_secrets(client)
  let credential =
    obj([
      #("clientId", dynamic.string(id)),
      #("issuer", dynamic.string(issuer)),
      #("state", dynamic.string("signed_in")),
    ])
  let stored =
    oauth.signed_in(
      obj([#("mcp", obj([#("docs", before)]))]),
      "docs",
      credential,
    )
  let refused = case client {
    Some(#(saved, _)) if saved != id -> True
    Some(#(_, Some(bound))) if bound != issuer -> True
    _ -> False
  }
  case refused {
    True -> {
      let assert Error(_) = stored
      Nil
    }
    False -> {
      let assert Ok(creds) = stored
      let assert Ok(after) =
        decode.run(creds, decode.at(["mcp", "docs"], decode.dynamic))
      let wanted = case client {
        Some(#(saved, None)) -> Some(#(saved, Some(issuer)))
        _ -> client
      }
      assert saved_client(after) == wanted
      assert servers.fingerprint(config, after)
        == servers.fingerprint(config, before)
    }
  }
}

/// Two sign-ins began while the configured client was unbound and finished
/// at different issuers. Whichever is stored first binds the client, and the
/// other is refused, so the saved credential and the binding name one
/// issuer, in either order.
pub fn the_first_sign_in_stored_binds_and_the_other_is_refused_test() -> Nil {
  let unbound =
    obj([#("mcp", obj([#("docs", server_secrets(Some(#("a", None))))]))])
  let at = fn(issuer) {
    obj([
      #("clientId", dynamic.string("a")),
      #("issuer", dynamic.string(issuer)),
      #("access", dynamic.string("token from " <> issuer)),
      #("state", dynamic.string("signed_in")),
    ])
  }
  use #(first, second) <- list.each([
    #("https://one.example", "https://two.example"),
    #("https://two.example", "https://one.example"),
  ])
  let assert Ok(creds) = oauth.signed_in(unbound, "docs", at(first))
  let assert Error(_) = oauth.signed_in(creds, "docs", at(second))
  let assert Ok(secrets) =
    decode.run(creds, decode.at(["mcp", "docs"], decode.dynamic))
  assert saved_client(secrets) == Some(#("a", Some(first)))
  assert decode.run(secrets, decode.at(["oauth", "access"], decode.string))
    == Ok("token from " <> first)
}

/// One server's secrets holding `client` as its configured client.
/// A sign-in that began before the configured client changed, or one that
/// registered a client of its own before a client was configured, finishes
/// with a credential from another client. Whether or not the configured
/// client is bound, and whatever the issuer, it is refused and stores
/// nothing; with no client configured, a registered client's sign-in is kept.
pub fn a_sign_in_without_the_configured_client_is_refused_test() -> Nil {
  let at = fn(id, issuer) {
    obj([
      #("clientId", dynamic.string(id)),
      #("issuer", dynamic.string(issuer)),
      #("state", dynamic.string("signed_in")),
    ])
  }
  let creds = fn(client) {
    obj([#("mcp", obj([#("docs", server_secrets(client))]))])
  }
  // The client changed from "a" to "b" while a sign-in with "a" ran.
  assert oauth.signed_in(
      creds(Some(#("b", None))),
      "docs",
      at("a", "https://one.example"),
    )
    == Error(
      "the configured OAuth client changed while this sign-in ran; sign in again",
    )
  // A registered client's sign-in finished after "a", bound to one.example,
  // was configured.
  use issuer <- list.each(["https://one.example", "https://two.example"])
  let bound = creds(Some(#("a", Some("https://one.example"))))
  let assert Error(_) =
    oauth.signed_in(bound, "docs", at("registered-1", issuer))
  let assert Ok(kept) =
    oauth.signed_in(creds(None), "docs", at("registered-1", issuer))
  assert decode.run(
      kept,
      decode.at(["mcp", "docs", "oauth", "clientId"], decode.string),
    )
    == Ok("registered-1")
}

/// A saved sign-in from another issuer than the one the configured client is
/// bound to is never sent or refreshed, fresh or expired: the server asks for
/// a sign-in instead and the record loses its tokens. One from the bound
/// issuer is sent as before.
pub fn a_saved_sign_in_from_another_issuer_is_not_used_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("bound_refresh")
  let refusal =
    "the saved sign-in is not from https://one.example, which the configured OAuth client is bound to; sign in again"
  let later = albedo_clock.system_ms() + 3_600_000
  list.each([later, 0], fn(expires) {
    write_bound_sign_in(home, url, "https://two.example", expires, unreachable)
    assert oauth.access(home, "docs", url, None) == Error(refusal)
    assert saved_tokens(home) == #(Some("needs_sign_in"), None, None)
  })
  write_bound_sign_in(home, url, "https://one.example", later, unreachable)
  assert oauth.access(home, "docs", url, None) == Ok(Some("token"))
}

/// A refresh keeps its answer only if the sign-in's issuer is still the
/// configured client's binding when the answer is stored. The token endpoint
/// here binds the client to another issuer before it answers, as a settings
/// update made while the request was out would: nothing from the refresh is
/// stored, the record loses its tokens, and the new binding stays. Without
/// that move the refreshed tokens are stored and sent.
pub fn a_refresh_answered_after_the_binding_moved_is_discarded_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  {
    use home <- with_temp_home("refresh_kept")
    use endpoint <- with_token_endpoint(home, "keep")
    write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
    assert oauth.access(home, "docs", url, None) == Ok(Some("fresh"))
    assert saved_tokens(home)
      == #(Some("signed_in"), Some("fresh"), Some("fresher"))
  }
  use home <- with_temp_home("refresh_rebound")
  use endpoint <- with_token_endpoint(home, "rebind")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  assert oauth.access(home, "docs", url, None)
    == Error(
      "the saved sign-in is not from https://two.example, which the configured OAuth client is bound to; sign in again",
    )
  assert saved_tokens(home) == #(Some("needs_sign_in"), None, None)
  let assert Ok(servers) = credentials.mcp_secrets(home)
  let assert Ok(secrets) = dict.get(servers, "docs")
  assert saved_client(secrets) == Some(#("a", Some("https://two.example")))
}

/// A public server's saved token endpoint at a loopback address is never
/// asked: a refresh's socket is checked for the address it reached before
/// its first byte, so the sign-in keeps its tokens and the refused token is
/// not sent again.
pub fn a_refresh_reaches_no_private_endpoint_a_public_server_named_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("refresh_private")
  use endpoint <- with_token_endpoint(home, "keep")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  assert oauth.access(home, "docs", url, Some("token"))
    == Error("could not refresh the sign-in: " <> oauth_targets.refusal)
  assert saved_tokens(home)
    == #(Some("signed_in"), Some("token"), Some("refresh"))
}

/// A refresh refused with `invalid_client` says the client albedo
/// registered is gone, so its registration goes with the sign-in and the
/// next sign-in registers again; `invalid_grant` leaves the registration.
pub fn an_unknown_client_takes_its_registration_with_it_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  let registration =
    obj([
      #("issuer", dynamic.string("http://127.0.0.1/as")),
      #("redirectUri", dynamic.string("http://127.0.0.1:33418/callback")),
      #("clientId", dynamic.string("registered")),
    ])
  let seen = process.new_subject()
  list.each(["401:invalid_client", "400:invalid_grant"], fn(answer) {
    use home <- with_temp_home("refresh_unknown_client")
    use endpoint <- with_token_endpoint(home, "answer:" <> answer)
    let record =
      obj([
        #("resource", dynamic.string(url)),
        #("state", dynamic.string("signed_in")),
        #("access", dynamic.string("token")),
        #("expires", dynamic.int(0)),
        #("refresh", dynamic.string("refresh")),
        #("tokenEndpoint", dynamic.string(endpoint)),
        #("issuer", dynamic.string("http://127.0.0.1/as")),
        #("clientId", dynamic.string("registered")),
        #("registration", registration),
      ])
    write_creds(
      home,
      obj([#("mcp", obj([#("docs", obj([#("oauth", record)]))]))]),
    )
    configure_docs(home, url)
    let assert Error(_) = oauth.access(home, "docs", url, None)
    let assert Ok(servers) = credentials.mcp_secrets(home)
    let assert Ok(secrets) = dict.get(servers, "docs")
    let kept =
      decode.run(secrets, decode.at(["oauth", "registration"], decode.dynamic))
      |> result.is_ok
    process.send(seen, #(answer, kept, saved_tokens(home).2))
  })
  let outcomes =
    list.map([Nil, Nil], fn(_) {
      let assert Ok(outcome) = process.receive(seen, 0)
      outcome
    })
  assert outcomes
    == [
      #("401:invalid_client", False, None),
      #("400:invalid_grant", True, None),
    ]
}

/// A refresh refused with `invalid_client` drops only the registration it
/// used: one for another client, saved while the refresh was in flight,
/// stays for the next sign-in.
pub fn a_refused_client_takes_only_its_own_registration_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  use home <- with_temp_home("refresh_registered")
  use endpoint <- with_token_endpoint(home, "registered:401:invalid_client")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  assert oauth.access(home, "docs", url, Some("token"))
    == Error("the saved sign-in expired; sign in again")
  let assert Ok(servers) = credentials.mcp_secrets(home)
  let assert Ok(secrets) = dict.get(servers, "docs")
  assert decode.run(
      secrets,
      decode.at(["oauth", "registration", "clientId"], decode.string),
    )
    == Ok("new-cid")
}

/// Only a refresh refused with `invalid_grant` (400) or `invalid_client` (400
/// or 401) means the grant or the client is gone (RFC 6749 section 5.2), so
/// the server needs a sign-in again; any other refusal, a rate limit or an
/// outage, whatever error its body names, keeps the refresh token for the
/// next try, and the refused token is not sent again.
pub fn only_a_gone_grant_or_client_ends_the_sign_in_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  let answers = [
    #("400:invalid_grant", False),
    #("401:invalid_client", False),
    #("400:invalid_request", True),
    #("400:unsupported_grant_type", True),
    #("400:", True),
    #("403:access_denied", True),
    #("429:", True),
    #("503:temporarily_unavailable", True),
    // The status decides too: a gateway or rate limit carrying those
    // errors says nothing about the grant.
    #("503:invalid_grant", True),
    #("500:invalid_client", True),
    #("429:invalid_grant", True),
    #("401:invalid_grant", True),
    #("400:invalid_client", False),
  ]
  let seen = process.new_subject()
  list.each(answers, fn(answer) {
    use home <- with_temp_home("refresh_refused")
    use endpoint <- with_token_endpoint(home, "answer:" <> answer.0)
    write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
    let assert Error(_) = oauth.access(home, "docs", url, Some("token"))
    process.send(seen, #(answer.0, saved_tokens(home).2 == Some("refresh")))
  })
  let kept =
    list.map(answers, fn(_) {
      let assert Ok(outcome) = process.receive(seen, 0)
      outcome
    })
  assert kept == answers
}

/// An answer the HTTP client cannot read, such as one with a header that is
/// not UTF-8, fails the refresh like an unreachable server: the caller gets
/// an error, never a crash, and the refresh token is kept.
pub fn an_unreadable_answer_fails_the_refresh_without_a_crash_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  use home <- with_temp_home("refresh_latin1")
  use endpoint <- with_token_endpoint(home, "latin1")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  let assert Ok(Error(reason)) =
    albedo_protect.rescue(fn() {
      oauth.access(home, "docs", url, Some("token"))
    })
  assert string.starts_with(
    reason,
    "could not refresh the sign-in: could not reach",
  )
  assert saved_tokens(home).2 == Some("refresh")
}

/// A refresh's answer is applied only to the record the refresh read: a
/// sign-in saved while it was in flight keeps its tokens and registration,
/// whatever the old authorization server answers, and its token is sent.
pub fn a_refresh_answer_never_overwrites_a_newer_sign_in_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  let modes = [
    "newer:400:invalid_grant",
    "newer:400:invalid_client",
    "newer:200:",
  ]
  let wrong =
    list.filter(modes, fn(mode) {
      let seen = process.new_subject()
      {
        use home <- with_temp_home("refresh_newer")
        use endpoint <- with_token_endpoint(home, mode)
        write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
        let sent = oauth.access(home, "docs", url, Some("token"))
        let assert Ok(servers) = credentials.mcp_secrets(home)
        let assert Ok(secrets) = dict.get(servers, "docs")
        let registration =
          decode.run(
            secrets,
            decode.at(["oauth", "registration", "clientId"], decode.string),
          )
        process.send(seen, #(sent, saved_tokens(home), registration))
      }
      let assert Ok(outcome) = process.receive(seen, 0)
      outcome
      != #(
        Ok(Some("newer")),
        #(Some("signed_in"), Some("newer"), Some("newer-refresh")),
        Ok("new-cid"),
      )
    })
  assert wrong == []
}

/// What a server sends cannot grow its sign-in record past what a real one
/// needs, so it cannot fill the creds.json every credential shares: a 401's
/// resource_metadata is kept only as a URL discovery may use, of at most
/// 2 KiB, and a refresh answering a token past 64 KiB is refused like one
/// albedo cannot send, leaving a record that needs a sign-in.
pub fn a_server_cannot_grow_its_sign_in_record_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  use home <- with_temp_home("record_bounds")
  use endpoint <- with_token_endpoint(home, "big")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  let client.Auth(token: _, challenged:) = oauth.auth(home, "docs", url, [])
  let kept = fn(named) {
    let _ = challenged(401, "Bearer resource_metadata=\"" <> named <> "\"")
    let assert Ok(servers) = credentials.mcp_secrets(home)
    let assert Ok(secrets) = dict.get(servers, "docs")
    decode.run(secrets, decode.at(["oauth", "resourceMetadata"], decode.string))
    |> option.from_result
  }
  let usable = "http://127.0.0.1/.well-known/oauth-protected-resource/mcp"
  assert kept("http://127.0.0.1/" <> string.repeat("a", 63_000)) == None
  assert kept("javascript:alert(1)") == None
  assert kept(usable) == Some(usable)
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  assert oauth.access(home, "docs", url, None)
    == Error("the saved sign-in expired; sign in again")
  assert saved_tokens(home) == #(Some("needs_sign_in"), None, None)
  let assert Ok(bytes) = albedo_file.read(albedo_file.join(home, "creds.json"))
  assert bit_array.byte_size(bytes) < 4096
}

/// A large token under the bound, such as an enterprise JWT full of group
/// claims, is kept and sent.
pub fn a_large_token_under_the_bound_is_kept_test() -> Nil {
  let url = "http://127.0.0.1/mcp"
  use home <- with_temp_home("record_large")
  use endpoint <- with_token_endpoint(home, "big:40000")
  write_bound_sign_in(home, url, "https://one.example", 0, endpoint)
  let assert Ok(Some(token)) = oauth.access(home, "docs", url, None)
  assert string.length(token) == 40_000
}

/// A token endpoint no request reaches.
const unreachable = "http://127.0.0.1:1/token"

/// Configures `docs` at `url` and saves it with client `a` bound to
/// https://one.example and a sign-in at `issuer` that expires at `expires`
/// and refreshes at `endpoint`.
fn write_bound_sign_in(
  home: String,
  url: String,
  issuer: String,
  expires: Int,
  endpoint: String,
) -> Nil {
  let assert Ok(client) =
    decode.run(
      server_secrets(Some(#("a", Some("https://one.example")))),
      decode.at(["oauthClient"], decode.dynamic),
    )
  let record =
    obj([
      #("resource", dynamic.string(url)),
      #("state", dynamic.string("signed_in")),
      #("issuer", dynamic.string(issuer)),
      #("access", dynamic.string("token")),
      #("expires", dynamic.int(expires)),
      #("refresh", dynamic.string("refresh")),
      #("tokenEndpoint", dynamic.string(endpoint)),
      #("clientId", dynamic.string("a")),
    ])
  let docs = obj([#("oauthClient", client), #("oauth", record)])
  write_creds(home, obj([#("mcp", obj([#("docs", docs)]))]))
  configure_docs(home, url)
}

/// A step-up challenge keeps only scope tokens: a bounded number of bounded
/// ones, none holding the sign-in's token, and the reason saved and shown
/// with them is one bounded line.
pub fn a_step_up_keeps_only_scope_tokens_test() -> Nil {
  use home <- with_temp_home("step_up")
  let url = "https://docs.example/mcp"
  let later = albedo_clock.system_ms() + 3_600_000
  write_bound_sign_in(home, url, "https://one.example", later, "")
  let extra =
    list.repeat("x", 100)
    |> list.index_map(fn(word, n) { word <> int.to_string(n + 1) })
  let scope =
    ["files:write", "naïve", "a\\\"b", "echo-token", string.repeat("w", 300)]
    |> list.append(extra)
    |> string.join(" ")
  let header = "Bearer error=\"insufficient_scope\", scope=\"" <> scope <> "\""
  let client.Auth(token: _, challenged:) = oauth.auth(home, "docs", url, [])
  let reason = challenged(403, header)
  let field = fn(key) {
    let assert Ok(servers) = credentials.mcp_secrets(home)
    let assert Ok(secrets) = dict.get(servers, "docs")
    let assert Ok(value) =
      decode.run(secrets, decode.at(["oauth", key], decode.string))
    value
  }
  let asked = string.split(field("stepUp"), " ")
  assert list.take(asked, 2) == ["files:write", "x1"]
  assert list.length(asked) <= 64
  assert !list.any(asked, fn(word) {
    string.contains(word, "token") || string.length(word) > 256
  })
  assert field("reason") == reason
  assert string.starts_with(
    reason,
    "the server needs wider access (files:write x1",
  )
  assert scalars.length(reason) <= 256
}

/// The state, access token and refresh token of `docs`'s saved sign-in.
fn saved_tokens(
  home: String,
) -> #(Option(String), Option(String), Option(String)) {
  let assert Ok(servers) = credentials.mcp_secrets(home)
  let assert Ok(secrets) = dict.get(servers, "docs")
  let field = fn(key) {
    decode.run(secrets, decode.at(["oauth", key], decode.string))
    |> option.from_result
  }
  #(field("state"), field("access"), field("refresh"))
}

/// Runs `body` with the URL of a loopback token endpoint that answers every
/// POST with the access token "fresh" and refresh token "fresher". In mode
/// "rebind" it first binds `docs`'s configured client in `home`'s creds.json
/// to https://two.example; in mode "answer:<status>:<error>" it answers with
/// that status and OAuth error instead, none when it is empty; in mode
/// "latin1" it answers with a header that is not UTF-8; in mode
/// "registered:<status>:<error>" it first saves only the registration
/// "new-cid" to `docs`, then answers as "answer:" does; in mode
/// "newer:<status>:<error>" it first saves a newer sign-in to `docs`, with
/// the access token "newer" and the registration "new-cid", then answers as
/// "answer:" does, or with tokens for "newer:200:"; in mode "big" its access
/// token is 70,000 bytes, and in "big:<size>" that many.
fn with_token_endpoint(
  home: String,
  mode: String,
  body: fn(String) -> Nil,
) -> Nil {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let creds = albedo_file.join(home, "creds.json")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", "-c", token_script(), creds, mode]),
      albedo_ports.Line(4096),
      albedo_ports.UseStdio,
      albedo_ports.Binary,
      albedo_ports.ExitStatus,
      albedo_ports.Hide,
    ])
  let assert Ok(albedo_ports.LineData(line, True)) =
    albedo_ports.next(port, 20_000)
  let assert Ok(origin) = json.parse_bits(line, decode.string)
  albedo_protect.finally(fn() { body(origin <> "/token") }, fn() {
    albedo_ports.close(port)
  })
}

fn token_script() -> String {
  [
    "import json, sys, threading",
    "from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer",
    "creds, mode = sys.argv[1], sys.argv[2]",
    "class Handler(BaseHTTPRequestHandler):",
    "    def log_message(self, *args):",
    "        pass",
    "    def do_POST(self):",
    "        self.rfile.read(int(self.headers.get('content-length') or 0))",
    "        if mode.startswith(('newer:', 'registered:')):",
    "            with open(creds) as f:",
    "                document = json.load(f)",
    "            newer = {'access': 'newer', 'refresh': 'newer-refresh', 'expires': 0} if mode.startswith('newer:') else {}",
    "            newer['registration'] = {'issuer': 'https://one.example', 'clientId': 'new-cid'}",
    "            document['mcp']['docs']['oauth'].update(newer)",
    "            with open(creds, 'w') as f:",
    "                json.dump(document, f)",
    "        answer = mode.split(':', 1)[1] if mode.startswith(('newer:', 'registered:')) else mode",
    "        if mode.startswith(('answer:', 'newer:4', 'registered:4')):",
    "            status, error = answer.split(':')[-2:]",
    "            data = json.dumps({'error': error} if error else {}).encode()",
    "            self.send_response(int(status))",
    "            self.send_header('content-type', 'application/json')",
    "            self.send_header('content-length', str(len(data)))",
    "            self.end_headers()",
    "            return self.wfile.write(data)",
    "        if mode == 'latin1':",
    "            self.send_response(200)",
    "            self.send_header('x-name', '\\xff')",
    "            self.send_header('content-length', '2')",
    "            self.end_headers()",
    "            return self.wfile.write(b'{}')",
    "        if mode.startswith('big'):",
    "            size = int(mode.split(':')[1]) if ':' in mode else 70000",
    "            tokens = {'access_token': 'x' * size, 'token_type': 'Bearer', 'refresh_token': 'fresher'}",
    "            data = json.dumps(tokens).encode()",
    "            self.send_response(200)",
    "            self.send_header('content-type', 'application/json')",
    "            self.send_header('content-length', str(len(data)))",
    "            self.end_headers()",
    "            return self.wfile.write(data)",
    "        if mode == 'rebind':",
    "            with open(creds) as f:",
    "                document = json.load(f)",
    "            document['mcp']['docs']['oauthClient']['issuer'] = 'https://two.example'",
    "            with open(creds, 'w') as f:",
    "                json.dump(document, f)",
    "        tokens = {'access_token': 'fresh', 'token_type': 'Bearer', 'refresh_token': 'fresher', 'expires_in': 3600}",
    "        data = json.dumps(tokens).encode()",
    "        self.send_response(200)",
    "        self.send_header('content-type', 'application/json')",
    "        self.send_header('content-length', str(len(data)))",
    "        self.end_headers()",
    "        self.wfile.write(data)",
    "server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)",
    "threading.Thread(target=server.serve_forever, daemon=True).start()",
    "print(json.dumps('http://127.0.0.1:%d' % server.server_address[1]), flush=True)",
    "for line in sys.stdin:",
    "    pass",
  ]
  |> string.join("\n")
}

/// Configures `docs` as an HTTP server at `url`, as a server whose sign-in
/// is written must be.
fn configure_docs(home: String, url: String) -> Nil {
  let docs =
    obj([#("type", dynamic.string("http")), #("url", dynamic.string(url))])
  write_extensions(
    home,
    obj([#("mcp", obj([#("servers", obj([#("docs", docs)]))]))]),
  )
}

fn server_secrets(client: Option(#(String, Option(String)))) -> Dynamic {
  case client {
    None -> obj([])
    Some(#(id, issuer)) -> {
      let bound = case issuer {
        Some(issuer) -> [#("issuer", dynamic.string(issuer))]
        None -> []
      }
      obj([
        #(
          "oauthClient",
          obj([
            #("clientId", dynamic.string(id)),
            #("clientSecret", dynamic.string("secret")),
            ..bound
          ]),
        ),
      ])
    }
  }
}

fn saved_client(secrets: Dynamic) -> Option(#(String, Option(String))) {
  let decoder = {
    use id <- decode.field("clientId", decode.string)
    use _ <- decode.field("clientSecret", decode.string)
    use issuer <- decode.optional_field(
      "issuer",
      None,
      decode.map(decode.string, Some),
    )
    decode.success(#(id, issuer))
  }
  decode.run(secrets, decode.at(["oauthClient"], decoder))
  |> option.from_result
}

/// Saved client metadata no refresh can use refuses access whether or not
/// the server refused the token yet: the expired token is never sent, and
/// the answer is the metadata error, not a refresh that could not be asked.
fn assert_metadata_refused(home: String, url: String) -> Nil {
  let unasked = oauth.access(home, "docs", url, None)
  let assert Error(_) = unasked
  assert oauth.access(home, "docs", url, Some("tok")) == unasked
}

pub fn refresh_rejects_malformed_resource_and_client_metadata_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("refresh")
  use bad <- albedo_property.run(20, non_string_generator())

  let bad_resource_creds =
    obj([
      #(
        "mcp",
        obj([
          #(
            "docs",
            obj([
              #(
                "oauth",
                obj([
                  #("resource", dynamic.string(url)),
                  #("state", dynamic.string("signed_in")),
                  #("access", dynamic.string("tok")),
                  #("expires", dynamic.int(0)),
                  #("refresh", dynamic.string("ref")),
                  #("resourceParameter", bad),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ])
  write_creds(home, bad_resource_creds)
  assert oauth.access(home, "docs", url, None)
    == Error("MCP OAuth resourceParameter must be a string")

  let endpoint = #(
    "tokenEndpoint",
    dynamic.string("https://auth.example/token"),
  )
  let client_id = #("clientId", dynamic.string("cid"))
  list.each(
    [
      [#("tokenEndpoint", bad), client_id],
      [endpoint, #("clientId", bad)],
      [client_id],
      [endpoint],
    ],
    fn(metadata) {
      write_creds(home, client_creds(url, metadata))
      assert_metadata_refused(home, url)
    },
  )
}

/// Saved metadata whose endpoint or client ID is a string no token request
/// can use is refused like a missing or mistyped one, rather than sending
/// the expired token when the request cannot be made.
pub fn refresh_rejects_unusable_client_metadata_strings_test() -> Nil {
  let url = "https://mcp.example/mcp"
  use home <- with_temp_home("refresh_strings")
  let client_id = #("clientId", dynamic.string("cid"))
  let endpoints = [
    "", "token", "/token", "auth.example/token", "ftp://auth.example/token",
    "https://", "https:///token", "file:///token",
  ]
  list.each(endpoints, fn(endpoint) {
    write_creds(
      home,
      client_creds(url, [
        #("tokenEndpoint", dynamic.string(endpoint)),
        client_id,
      ]),
    )
    assert_metadata_refused(home, url)
  })
  write_creds(
    home,
    client_creds(url, [
      #("tokenEndpoint", dynamic.string("https://auth.example/token")),
      #("clientId", dynamic.string("")),
    ]),
  )
  assert_metadata_refused(home, url)
}

/// A creds document whose `docs` sign-in has expired and holds a refresh
/// token, with `metadata` as its client fields.
fn client_creds(url: String, metadata: List(#(String, Dynamic))) -> Dynamic {
  obj([
    #(
      "mcp",
      obj([
        #(
          "docs",
          obj([
            #(
              "oauth",
              obj([
                #("resource", dynamic.string(url)),
                #("state", dynamic.string("signed_in")),
                #("access", dynamic.string("tok")),
                #("expires", dynamic.int(0)),
                #("refresh", dynamic.string("ref")),
                #("resourceParameter", dynamic.string(url)),
                ..metadata
              ]),
            ),
          ]),
        ),
      ]),
    ),
  ])
}
