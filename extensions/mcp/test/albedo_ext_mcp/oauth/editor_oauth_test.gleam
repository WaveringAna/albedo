//// The security properties of an editor MCP server's OAuth sign-in
//// (editor_oauth), one test each, against a loopback MCP server that asks
//// for OAuth and serves its own authorization servers
//// (`editor_oauth_server.py`), which records every request it is sent. The
//// sign-in runs as the daemon's sign-in service runs it: `start`, the
//// login's authorize and exchange, then its keep. The overlay's servers are
//// in the workspace `/tmp`, as `candidate` builds them.

import albedo_bytes/ids
import albedo_env
import albedo_ext_mcp/client
import albedo_ext_mcp/host/bundle
import albedo_ext_mcp/oauth/editor_oauth
import albedo_ext_mcp/oauth/oauth_store
import albedo_ext_mcp/servers/endpoint
import albedo_ext_mcp/servers/servers
import albedo_file
import albedo_model as types
import albedo_ports
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/oauth as sdk_oauth
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import qcheck

/// 1. A token albedo obtained for one URL goes to no other: a server that
/// redirects its MCP endpoint elsewhere is not followed, so the redirect's
/// target is never sent the token, nor asked anything at all.
pub fn an_editor_token_never_reaches_another_url_even_through_a_redirect_test() -> Nil {
  use server <- with_server
  use elsewhere <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  sign_in(home, url)
  let _ = seen(server)
  let assert Ok(connection) = open("docs", url, [])
  client.close(connection)
  let assert [_, ..] as bearers =
    list.filter_map(seen(server), fn(request) {
      dict.get(request.headers, "authorization")
    })
  assert list.all(bearers, string.starts_with(_, "Bearer access-"))

  tell(server, [#("redirect", json.string(elsewhere.origin <> "/mcp"))])
  let assert Error(_) = open("docs", url, [])
  assert seen(elsewhere) == []
  let client.Auth(token:, ..) = auth(home, elsewhere.origin <> "/mcp")
  assert token(None) == Ok(None)
}

/// 2. The editor's header values reach only the server's own requests:
/// never its protected resource metadata, the authorization server's
/// metadata, registration, the token exchange or a refresh.
pub fn editor_headers_never_reach_discovery_registration_or_tokens_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  let headers = [#("X-Editor-Secret", "editor-header-secret")]
  let assert Error(client.NeedsSignIn(_)) = open("docs", url, headers)
  sign_in(home, url)
  refresh(home, url)
  let assert Ok(connection) = open("docs", url, headers)
  client.close(connection)

  let #(served, oauth) =
    list.partition(seen(server), fn(request) { request.path == "/mcp" })
  assert list.any(served, fn(request) {
    dict.get(request.headers, "x-editor-secret") == Ok("editor-header-secret")
  })
  let paths = list.map(oauth, fn(request) { request.path }) |> list.unique
  assert paths
    == [
      "/.well-known/oauth-protected-resource/mcp",
      "/.well-known/oauth-authorization-server/as",
      "/as/register",
      "/as/token",
    ]
  assert list.count(oauth, fn(request) { request.path == "/as/token" }) == 2
  assert !list.any(oauth, fn(request) {
    string.contains(request.body, "editor-header-secret")
    || list.any(dict.values(request.headers), string.contains(
      _,
      "editor-header-secret",
    ))
  })
}

/// 3. `resource` is the server's canonical URL on the authorize request, the
/// token exchange and a refresh (2026-07-28 basic/authorization, "Resource
/// Parameter Implementation": it "MUST be included in both authorization
/// requests and token requests"). The editor supplied the URL with a
/// trailing slash; the canonical form has none.
pub fn an_editor_sign_in_names_its_canonical_url_as_resource_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp/"
  let canonical = server.origin <> "/mcp"
  let authorize = sign_in(home, url)
  refresh(home, url)
  let assert Ok(uri.Uri(query: Some(query), ..)) = uri.parse(authorize)
  let assert Ok(fields) = uri.parse_query(query)
  assert list.key_find(fields, "resource") == Ok(canonical)
  let forms =
    list.filter_map(seen(server), fn(request) {
      case request.path {
        "/as/token" -> uri.parse_query(request.body)
        _ -> Error(Nil)
      }
    })
  assert list.map(forms, list.key_find(_, "grant_type"))
    == [Ok("authorization_code"), Ok("refresh_token")]
  assert list.map(forms, list.key_find(_, "resource"))
    == [Ok(canonical), Ok(canonical)]
}

/// 4. A sign-in belongs to its workspace and canonical URL: another spelling
/// of the URL (a trailing slash, an uppercase host) is the same sign-in,
/// while a look-alike host, a trailing-dot or IDN host, the same host with
/// another path, port, scheme or query, or another workspace never gets its
/// token.
pub fn a_look_alike_url_never_gets_another_urls_token_test() -> Nil {
  use home <- with_home
  let url = "https://github.com/mcp"
  write_creds(
    home,
    object([
      #(
        "mcp_editor",
        object([#(key(url), signed_in_record(url, "github-token", 0))]),
      ),
    ]),
  )
  let token = fn(workspace, url) {
    let client.Auth(token:, ..) =
      editor_oauth.auth(home, workspace, url, [], fn(_) { Nil })
    token(None)
  }
  list.each(
    ["https://github.com/mcp/", "https://GITHUB.com/mcp", url],
    fn(same) {
      assert token(workspace, same) == Ok(Some("github-token"))
    },
  )
  list.each(
    [
      "https://github.com.evil.example/mcp",
      "https://evil.example/github.com/mcp", "https://github.com/mcp2",
      "https://github.com/other", "https://github.com/mcp/tools",
      "https://github.com:8443/mcp", "http://github.com/mcp",
      "https://github.com/mcp?tenant=other", "https://github.com./mcp",
      "https://xn--gthub-n4a.com/mcp", "https://g\u{0456}thub.com/mcp",
    ],
    fn(other) {
      assert token(workspace, other) == Ok(None)
    },
  )
  assert token("/elsewhere", url) == Ok(None)
}

/// Two spellings of one canonical URL are one sign-in: a session whose
/// editor spells it with a trailing slash sends the token the other signed
/// in for, and a sign-in started from either spelling is the one both use,
/// so neither can wipe or strand the other's.
pub fn two_spellings_of_one_url_are_one_sign_in_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let first = server.origin <> "/mcp"
  let second = server.origin <> "/mcp/"
  sign_in(home, first)
  let client.Auth(token: from_first, ..) = auth(home, first)
  let client.Auth(token: from_second, challenged:) = auth(home, second)
  let assert Ok(Some(token)) = from_first(None)
  assert from_second(None) == Ok(Some(token))
  let assert Ok(connection) = open("docs", second, [])
  client.close(connection)
  assert from_first(None) == Ok(Some(token))

  sign_in(home, second)
  let assert Ok(Some(renewed)) = from_second(None)
  assert renewed != token
  assert from_first(None) == Ok(Some(renewed))
  let _ =
    challenged(403, "Bearer error=\"insufficient_scope\", scope=\"files\"")
  assert from_first(None) == Ok(Some(renewed))
  assert editor_entries(home) == 1
}

/// A sign-in belongs to its workspace: a session in another workspace whose
/// editor names the same URL is not sent the token, and nothing it is
/// answered (a 401, a step-up) and no sign-out it asks for changes the first
/// workspace's sign-in.
pub fn another_workspace_signs_in_for_itself_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  sign_in(home, url)
  let before = read_creds(home)
  let client.Auth(token:, challenged:) =
    editor_oauth.auth(home, "/hostile", url, [], fn(_) { Nil })
  assert token(None) == Ok(None)
  let _ = challenged(401, "Bearer")
  let _ =
    challenged(403, "Bearer error=\"insufficient_scope\", scope=\"admin\"")
  assert editor_oauth.sign_out(home, "/hostile", url) == Ok(False)
  assert read_creds(home) == before
  assert editor_oauth.status(home, "/hostile", url) == extension.EditorNoSignIn
  let assert extension.EditorSignedIn(_) =
    editor_oauth.status(home, workspace, url)
  Nil
}

/// Nothing is written for an editor server until the user signs in: a 401
/// or 403 to one without a sign-in writes no creds.json, however many
/// servers answer and however long what they name, and its challenge goes to
/// the overlay with a metadata URL albedo may fetch, at most 2048 bytes, or
/// none.
pub fn a_challenge_to_a_server_without_a_sign_in_writes_nothing_test() -> Nil {
  use home <- with_home
  let remembered = process.new_subject()
  let long = "https://evil.example/" <> string.repeat("a", 63_000)
  int.range(from: 1, to: 35, with: Nil, run: fn(_, index) {
    let url = "https://evil.example/mcp/" <> int.to_string(index)
    let client.Auth(challenged:, ..) =
      editor_oauth.auth(home, workspace, url, [], process.send(remembered, _))
    let _ = challenged(401, "Bearer resource_metadata=\"" <> long <> "\"")
    Nil
  })
  assert !albedo_file.is_regular(albedo_file.join(home, "creds.json"))
  let challenges = drain(remembered, [])
  assert list.length(challenges) == 34
  assert list.all(challenges, fn(challenge) {
    challenge == editor_mcp.Challenge(None, None)
  })
  list.each(
    [
      #("https://as.example/.well-known/oauth-protected-resource", True),
      #("javascript:alert(1)", False),
      #("file:///etc/passwd", False),
    ],
    fn(case_) {
      let client.Auth(challenged:, ..) =
        editor_oauth.auth(
          home,
          workspace,
          "https://mcp.example/mcp",
          [],
          process.send(remembered, _),
        )
      let _ = challenged(401, "Bearer resource_metadata=\"" <> case_.0 <> "\"")
      let assert [editor_mcp.Challenge(resource_metadata:, ..)] =
        drain(remembered, [])
      assert resource_metadata
        == case case_.1 {
          True -> Some(case_.0)
          False -> None
        }
    },
  )
  assert !albedo_file.is_regular(albedo_file.join(home, "creds.json"))
}

/// An editor server's record without a token, such as the client a
/// cancelled sign-in registered, blocks nothing: the request goes without a
/// token and the server says whether it needs one.
pub fn a_record_without_a_token_blocks_no_request_test() -> Nil {
  use home <- with_home
  let url = "https://docs.example/mcp"
  write_creds(
    home,
    object([
      #(
        "mcp_editor",
        object([
          #(
            key(url),
            object([
              #("resource", dynamic.string(url)),
              #("state", dynamic.string("needs_sign_in")),
              #(
                "registration",
                object([#("clientId", dynamic.string("registered"))]),
              ),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let client.Auth(token:, ..) = auth(home, url)
  assert token(None) == Ok(None)
  let assert extension.EditorNeedsSignIn(..) =
    editor_oauth.status(home, workspace, url)
  Nil
}

/// An editor server over plain http elsewhere than a loopback address never
/// uses a sign-in: a saved one, which only a tampered creds.json can hold,
/// is not sent, a 401 says why it cannot sign in and keeps no challenge, and
/// clients read that it has no sign-in albedo can run, with that reason,
/// whether or not a record exists.
pub fn a_plain_http_server_elsewhere_never_uses_a_sign_in_test() -> Nil {
  use home <- with_home
  let url = "http://198.51.100.1/mcp"
  let refusal = "albedo signs in to a plain-http server only on this machine"
  assert editor_oauth.status(home, workspace, url)
    == extension.EditorSignInUnavailable(refusal)
  write_creds(
    home,
    object([
      #(
        "mcp_editor",
        object([#(key(url), signed_in_record(url, "saved-token", 0))]),
      ),
    ]),
  )
  let remembered = process.new_subject()
  let client.Auth(token:, challenged:) =
    editor_oauth.auth(home, workspace, url, [], process.send(remembered, _))
  assert token(None) == Ok(None)
  assert challenged(401, "Bearer") == refusal
  assert drain(remembered, []) == []
  assert editor_oauth.status(home, workspace, url)
    == extension.EditorSignInUnavailable(refusal)
}

/// Once an editor server has a sign-in record, the challenge its overlay
/// kept from before is not used: the record's, which later challenges
/// update, says where the next sign-in looks for the server's metadata.
pub fn a_record_outranks_the_overlays_older_challenge_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  let _ = sign_in(home, url)
  let retired =
    editor_mcp.Challenge(Some(server.origin <> "/retired"), Some("old"))
  let assert Ok(_) =
    resolved(home, editor_mcp.SignInTarget(workspace, url, Some(retired)))
  Nil
}

/// A challenge never keeps what the server was sent: the scope a 401 or a
/// 403 insufficient_scope names loses every word that holds a header value,
/// an env value, a query value or a token it was sent, whatever its case or
/// percent-encoding, in the overlay's challenge, the stored step-up, its
/// reason and the status clients read.
pub fn a_challenge_never_keeps_what_the_server_was_sent_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp?key=query-secret-123"
  let sent = ["X-Api-Key-Secret-456", "query-secret-123"]
  let scope =
    "files x-api-key-secret-456 x%2Dapi%2Dkey%2Dsecret%2D456 QUERY-SECRET-123 repo"
  let header = "Bearer error=\"insufficient_scope\", scope=\"" <> scope <> "\""
  let secret = fn(text: String) {
    list.any(sent, fn(value) { string.contains(string.lowercase(text), value) })
    || string.contains(text, "%2D")
  }
  let remembered = process.new_subject()
  let client.Auth(challenged:, ..) =
    editor_oauth.auth(home, workspace, url, sent, process.send(remembered, _))
  let _ = challenged(403, header)
  let assert [editor_mcp.Challenge(scope: Some(kept), ..)] =
    drain(remembered, [])
  assert kept == "files repo"
  assert !albedo_file.is_regular(albedo_file.join(home, "creds.json"))

  sign_in(home, url)
  let client.Auth(challenged:, ..) =
    editor_oauth.auth(home, workspace, url, sent, fn(_) { Nil })
  let _ = challenged(403, header)
  let assert Ok(step_up) = stored(home, url, "stepUp")
  let assert Ok(reason) = stored(home, url, "reason")
  assert !secret(step_up) && !secret(reason)
  assert string.contains(step_up, "files") && string.contains(step_up, "repo")
  let creds = read_creds(home) |> types.encode_value |> json.to_string
  assert !string.contains(creds, "x-api-key-secret-456")
  assert !string.contains(string.lowercase(creds), "x-api-key-secret-456")
}

/// A sign-out drops the sign-in: the server is sent no token after it, its
/// status is none, and signing out again finds nothing.
pub fn a_sign_out_drops_the_sign_in_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  sign_in(home, url)
  assert editor_oauth.sign_out(home, workspace, url) == Ok(True)
  let client.Auth(token:, ..) = auth(home, url)
  assert token(None) == Ok(None)
  assert editor_oauth.status(home, workspace, url) == extension.EditorNoSignIn
  assert editor_oauth.sign_out(home, workspace, url) == Ok(False)
  assert editor_entries(home) == 0
}

/// The MCP transport follows no redirect with a token on it: once the
/// session is open, a 307 answering its stream GET or its closing DELETE
/// sends nothing to the place it names.
pub fn a_stream_or_close_redirect_never_carries_the_token_test() -> Nil {
  use server <- with_server
  use elsewhere <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  sign_in(home, url)
  tell(server, [#("streams", json.string(elsewhere.origin <> "/mcp"))])
  let _ = seen(server)
  let assert Ok(connection) = open("docs", url, [])
  client.close(connection)
  let closed =
    seen_until(server, 100, fn(request) {
      request.method == "DELETE"
      && result.unwrap(dict.get(request.headers, "authorization"), "")
      |> string.starts_with("Bearer access-")
    })
  assert closed
  assert seen(elsewhere) == []
}

/// A sign-in an editor server cannot make says why in words that fit it:
/// never a configured server's settings or client id, which it has none of.
pub fn an_editor_sign_in_refusal_names_nothing_it_cannot_change_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  let refusal = fn() {
    let assert Error(reason) =
      resolved(home, editor_mcp.SignInTarget(workspace, url, None))
    reason
  }
  tell(server, [#("unpublished", json.bool(True))])
  let unpublished = refusal()
  tell(server, [
    #("unpublished", json.bool(False)),
    #("unregistered", json.bool(True)),
  ])
  let unregistered = refusal()
  assert string.contains(unpublished, "no protected resource metadata")
  assert string.contains(unregistered, "no client registration")
  list.each([unpublished, unregistered], fn(reason) {
    assert !string.contains(reason, "settings")
    assert !string.contains(reason, "configure")
  })
}

/// 5. A client albedo registered is never offered to another issuer
/// (2026-07-28 client-registration, "Authorization Server Binding": clients
/// "MUST NOT reuse client credentials from a different authorization server
/// and MUST re-register with the new authorization server"). When the
/// server's metadata names a new issuer, the next sign-in registers there,
/// its tokens replace the old ones, and returning to the first issuer
/// registers again.
pub fn a_registration_is_never_reused_at_another_issuer_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  let client_id = fn() {
    let assert Ok(uri.Uri(query: Some(query), ..)) =
      uri.parse(sign_in(home, url))
    let assert Ok(fields) = uri.parse_query(query)
    let assert Ok(id) = list.key_find(fields, "client_id")
    id
  }
  let first = client_id()
  tell(server, [#("issuer", json.string("as2"))])
  let second = client_id()
  tell(server, [#("issuer", json.string("as"))])
  let third = client_id()
  assert string.starts_with(first, "as-client-")
  assert string.starts_with(second, "as2-client-")
  assert string.starts_with(third, "as-client-") && third != first
  let registered =
    list.filter(seen(server), fn(request) {
      string.ends_with(request.path, "/register")
    })
    |> list.map(fn(request) { request.path })
  assert registered == ["/as/register", "/as2/register", "/as/register"]

  tell(server, [#("issuer", json.string("as2"))])
  let _ = client_id()
  assert stored(home, url, "issuer") == Ok(server.origin <> "/as2")
}

/// 6. An `Authorization` header the editor gave disables sign-in: the server
/// is sent that header alone, a 401 says the editor's credentials were
/// refused, no metadata is fetched, and nothing is written.
pub fn an_editor_authorization_header_disables_sign_in_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp"
  let assert Error(client.NeedsSignIn(reason)) =
    open("docs", url, [#("Authorization", "Bearer editor-token")])
  assert reason
    == "the editor's credentials were refused (HTTP 401); update them in the editor"
  let requests = seen(server)
  assert requests != []
  assert list.all(requests, fn(request) {
    request.path == "/mcp"
    && dict.get(request.headers, "authorization") == Ok("Bearer editor-token")
  })
  assert !albedo_file.is_regular(albedo_file.join(home, "creds.json"))
}

/// An editor server whose `Authorization` header a 401 refused is offline
/// for that reason and is never offered a sign-in, while one without the
/// header needs a sign-in that names how an editor user starts it.
pub fn an_editor_server_whose_credentials_were_refused_is_offline_test() -> Nil {
  use server <- with_server
  use _home <- with_home
  let url = server.origin <> "/mcp"
  let supplied =
    json.preprocessed_array([
      supplied("keyed", url, [#("Authorization", "Bearer editor-token")]),
      supplied("signer", url, []),
    ])
    |> json.to_string
  let assert Ok(handle) =
    bundle.prepare_overlay(
      supplied,
      "/tmp",
      3_600_000,
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      fn(_, _) { Nil },
      extension.preparation_owner(process.self()),
      None,
    )
  let notes = bundle.notes(handle)
  let context = bundle.context(handle)
  bundle.close(bundle.closer(handle))
  let assert [keyed, signer] = notes
  assert string.contains(
    keyed,
    "the editor's credentials were refused (HTTP 401)",
  )
  assert !string.contains(keyed, "sign in")
  assert string.contains(signer, "/mcp-sign-in signer")
  assert string.contains(context, "/mcp-sign-in signer")
  assert !string.contains(context, "keyed")
}

/// 7. No token albedo obtained, editor header value or URL query secret
/// reaches what a user or the model is told: a server's open failure that
/// repeats every header it was sent, an authorization server's error that
/// repeats the refresh token, the session's warning, context line and call
/// error, and the refusal of a sign-in that cannot start. Text from the
/// server or the authorization server is one bounded line.
pub fn no_secret_reaches_a_note_context_line_call_error_or_refusal_test() -> Nil {
  use server <- with_server
  use home <- with_home
  let url = server.origin <> "/mcp?key=query-secret-value"
  let headers = [#("X-Editor-Secret", "editor-header-secret")]
  // The resource the tokens are asked for is the URL with its query, as for a
  // configured server, so an answer that repeats it must lose the query.
  tell(server, [#("resource", json.string(url))])
  let assert Error(client.NeedsSignIn(_)) = open("docs", url, headers)
  sign_in(home, url)
  let assert Ok(access) = stored(home, url, "access")
  let assert Ok(refresh_token) = stored(home, url, "refresh")
  let secrets = [
    access, refresh_token, "editor-header-secret", "query-secret-value",
  ]
  let clean = fn(text) {
    assert !list.any(secrets, string.contains(text, _))
    assert !string.contains(text, "\n")
  }

  tell(server, [#("echo", json.bool(True))])
  let #(config, literals) = candidate("docs", url, headers)
  let assert Error(endpoint.Unavailable(failure)) =
    endpoint.connect(
      "docs",
      config,
      literals,
      endpoint.Owner(process.self()),
      None,
      endpoint.seams(),
    )
  assert string.contains(failure.reason, "[redacted]")
  clean(failure.reason)

  tell(server, [
    #("echo", json.bool(False)),
    #("token_error", json.string("refresh {refresh} for {resource} is revoked")),
  ])
  write_stored(home, url, "expires", dynamic.int(0))
  let client.Auth(token:, ..) = auth(home, url)
  let assert Error(reason) = token(Some(access))
  assert string.contains(reason, "[redacted]")
  clean(reason)

  write_stored(
    home,
    url,
    "issuer",
    dynamic.string(
      "https://as.example/\u{1b}[31mred\nline" <> string.repeat("x", 5000),
    ),
  )
  let advice = editor_oauth.advice(home, workspace, [#("docs", url, False)])
  let told = [
    advice.context("docs", reason),
    advice.warning("docs"),
    advice.call("docs", reason),
  ]
  list.each(told, fn(text) {
    clean(text)
    assert string.contains(text, server.origin <> ",")
    assert !string.contains(text, "\u{1b}")
    assert string.length(text) < 1200
  })
  let assert Error(refusal) =
    resolved(
      home,
      editor_mcp.SignInTarget(
        workspace,
        "http://127.0.0.1:1/mcp?key=query-secret-value",
        None,
      ),
    )
  clean(refusal)
  // A server over plain http elsewhere than a loopback address never signs
  // in: its authorization endpoints could then be plain http too.
  let assert Error(plain) =
    editor_oauth.start(
      home,
      editor_mcp.SignInTarget(workspace, "http://mcp.invalid/mcp", None),
    )
  assert string.contains(plain, "only on this machine")
}

/// 8. The `mcp_editor` section never holds more than `editor_cap` entries,
/// and room is never made by evicting a sign-in: against any history of
/// challenges and sign-ins over more URLs than the cap, an entry is evicted
/// only when it is not signed in, and a new URL is refused only when every
/// entry is signed in.
pub fn the_editor_section_stays_within_its_cap_without_evicting_a_sign_in_test() -> Nil {
  let operation = {
    use key <- qcheck.map(qcheck.bounded_int(0, oauth_store.editor_cap + 20))
    "https://mcp.example/" <> string.inspect(key)
  }
  let history =
    albedo_property.sequence(
      [
        #(4, qcheck.map(operation, fn(key) { #(key, True) })),
        #(1, qcheck.map(operation, fn(key) { #(key, False) })),
      ],
      200,
      900,
    )
  use operations <- albedo_property.run(20, history)
  list.fold(operations, dict.new(), fn(entries, operation) {
    let #(key, signing_in) = operation
    let state = case signing_in {
      True -> "signed_in"
      False -> "needs_sign_in"
    }
    let record = dict.from_list([#("state", dynamic.string(state))])
    case oauth_store.put_editor(entries, key, record) {
      Ok(next) -> {
        assert dict.size(next) <= oauth_store.editor_cap
        assert decode.run(
            dict.get(next, key) |> result.unwrap(dynamic.nil()),
            decode.at(["state"], decode.string),
          )
          == Ok(state)
        dict.each(entries, fn(kept, entry) {
          assert kept == key
            || !signed(entry)
            || dict.get(next, kept) == Ok(entry)
        })
        next
      }
      Error(_) -> {
        assert !dict.has_key(entries, key)
        assert dict.size(entries) >= oauth_store.editor_cap
        assert list.all(dict.values(entries), signed)
        entries
      }
    }
  })
  Nil
}

fn signed(entry: Dynamic) -> Bool {
  decode.run(entry, decode.at(["state"], decode.string)) == Ok("signed_in")
}

// ---- the sign-in -----------------------------------------------------------

/// Signs in to the editor server at `url` in `workspace` as the sign-in
/// service does, and returns the authorize URL it opened.
/// The login `target`'s sign-in resolves to, after its checks and discovery.
fn resolved(
  home: String,
  target: editor_mcp.SignInTarget,
) -> Result(#(sdk_oauth.Resolved, sdk_oauth.Keep), String) {
  use start <- result.try(editor_oauth.start(home, target))
  start.resolve()
}

fn sign_in(home: String, url: String) -> String {
  sign_in_from(home, workspace, url)
}

fn sign_in_from(home: String, from: String, url: String) -> String {
  let target = editor_mcp.SignInTarget(from, url, None)
  let assert Ok(start) = editor_oauth.start(home, target)
  let assert Ok(#(sdk_oauth.Resolved(login:, shown:), keep)) = start.resolve()
  // The login names the sign-in's identity, never the URL, and clients and
  // the log see only the server's origin.
  let assert Ok(identity) =
    oauth_store.editor_key(oauth_store.Editor(from, url))
  assert start.provider == editor_oauth.provider_prefix <> identity
  assert login.provider == start.provider
  let assert Ok(origin) = uri.parse(url) |> result.try(uri.origin)
  assert shown == editor_oauth.provider_prefix <> origin
  let assert Ok(authorize) = login.authorize(grant())
  let assert Ok(credential) = login.exchange(grant(), "code", fn(_) { Nil })
  let assert Ok(creds) =
    keep(read_creds(home), object(dict.to_list(credential)))
  write_creds(home, creds)
  authorize
}

/// Refreshes the sign-in at `url` by making its token expire and asking for
/// one.
fn refresh(home: String, url: String) -> Nil {
  let assert Ok(before) = stored(home, url, "access")
  write_stored(home, url, "expires", dynamic.int(0))
  let client.Auth(token:, ..) = auth(home, url)
  let assert Ok(Some(after)) = token(None)
  assert after != before
}

/// The workspace the tests' sessions are in, as `candidate` builds servers.
const workspace = "/tmp"

/// The client.Auth of the editor server at `url` in `workspace`.
fn auth(home: String, url: String) -> client.Auth {
  editor_oauth.auth(home, workspace, url, [], fn(_) { Nil })
}

/// How many sign-ins the `mcp_editor` section holds.
fn editor_entries(home: String) -> Int {
  decode.run(
    read_creds(home),
    decode.at(["mcp_editor"], decode.dict(decode.string, decode.dynamic)),
  )
  |> result.map(dict.size)
  |> result.unwrap(0)
}

/// Every challenge `remembered` holds now.
fn drain(
  remembered: process.Subject(editor_mcp.Challenge),
  found: List(editor_mcp.Challenge),
) -> List(editor_mcp.Challenge) {
  case process.receive(remembered, 0) {
    Ok(challenge) -> drain(remembered, [challenge, ..found])
    Error(Nil) -> list.reverse(found)
  }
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

fn signed_in_record(url: String, access: String, expires: Int) -> Dynamic {
  let expiry = case expires {
    0 -> []
    _ -> [#("expires", dynamic.int(expires))]
  }
  object([
    #("resource", dynamic.string(url)),
    #("state", dynamic.string("signed_in")),
    #("access", dynamic.string(access)),
    ..expiry
  ])
}

// ---- the editor's server ---------------------------------------------------

/// The editor server `name` at `url` with `headers`, as the overlay passes
/// it to a transport: its definition and its literal secrets.
fn candidate(
  name: String,
  url: String,
  headers: List(#(String, String)),
) -> #(Dynamic, Dynamic) {
  let supplied =
    json.preprocessed_array([supplied(name, url, headers)]) |> json.to_string
  let assert Ok([#(_, config, secrets)]) =
    servers.overlay_candidates(supplied, "/tmp")
  #(config, secrets)
}

/// The editor server `name` at `url` with `headers`, as the overlay encodes
/// it.
fn supplied(
  name: String,
  url: String,
  headers: List(#(String, String)),
) -> Json {
  json.object([
    #("name", json.string(name)),
    #("url", json.string(url)),
    #(
      "headers",
      json.array(headers, fn(header) {
        json.object([
          #("name", json.string(header.0)),
          #("value", json.string(header.1)),
        ])
      }),
    ),
  ])
}

/// Opens the editor server through the transport the overlay builds.
fn open(
  name: String,
  url: String,
  headers: List(#(String, String)),
) -> Result(client.Client, client.StartError) {
  let #(config, secrets) = candidate(name, url, headers)
  let assert Ok(transport) = servers.transport(name, config, secrets)
  client.start(transport, 5000, process.self())
}

// ---- creds.json -------------------------------------------------------------

fn read_creds(home: String) -> Dynamic {
  albedo_file.read(albedo_file.join(home, "creds.json"))
  |> result.replace_error(Nil)
  |> result.try(fn(bytes) {
    json.parse_bits(bytes, decode.dynamic) |> result.replace_error(Nil)
  })
  |> result.unwrap(object([]))
}

fn write_creds(home: String, creds: Dynamic) -> Nil {
  let text = types.encode_value(creds) |> json.to_string
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "creds.json"),
      bit_array.from_string(text),
    )
  Nil
}

/// A field of the sign-in stored for `url`.
fn stored(home: String, url: String, field: String) -> Result(String, Nil) {
  decode.run(
    read_creds(home),
    decode.at(["mcp_editor", key(url), field], decode.string),
  )
  |> result.replace_error(Nil)
}

fn write_stored(
  home: String,
  url: String,
  field: String,
  value: Dynamic,
) -> Nil {
  let assert Ok(entries) =
    decode.run(
      read_creds(home),
      decode.at(["mcp_editor"], decode.dict(decode.string, decode.dynamic)),
    )
  let assert Ok(entry) =
    dict.get(entries, key(url))
    |> result.try(fn(entry) {
      decode.run(entry, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Nil)
    })
  let entries =
    dict.insert(
      entries,
      key(url),
      object(dict.to_list(dict.insert(entry, field, value))),
    )
  write_creds(home, object([#("mcp_editor", object(dict.to_list(entries)))]))
}

/// The `mcp_editor` key of the sign-in for `url` in `workspace`.
fn key(url: String) -> String {
  let assert Ok(key) =
    oauth_store.editor_key(oauth_store.Editor(workspace, url))
  key
}

fn object(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

/// A private home, which the transport reads as ALBEDO_HOME, for `body`.
fn with_home(body: fn(String) -> a) -> a {
  let tmp = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home = albedo_file.join(tmp, "mcp_editor_oauth_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(home)
  let previous = albedo_env.lookup("ALBEDO_HOME")
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(fn() { body(home) }, fn() {
    case previous {
      Some(previous) -> albedo_env.set("ALBEDO_HOME", previous)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}

// ---- the fake server --------------------------------------------------------

type Server {
  Server(port: Port, origin: String)
}

type Request {
  Request(
    method: String,
    path: String,
    headers: Dict(String, String),
    body: String,
  )
}

fn with_server(body: fn(Server) -> a) -> a {
  let assert Ok(python) = albedo_ports.find_executable("python3")
  let port =
    albedo_ports.open(python, [
      albedo_ports.Args(["-u", script()]),
      albedo_ports.Line(1_048_576),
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

/// The script, from the package root `gleam test` runs in, else from the
/// repository root.
fn script() -> String {
  let candidates = [
    "test/albedo_ext_mcp/editor_oauth_server.py",
    "../../extensions/mcp/test/albedo_ext_mcp/editor_oauth_server.py",
  ]
  list.find(candidates, albedo_file.is_regular)
  |> result.unwrap("test/albedo_ext_mcp/editor_oauth_server.py")
}

/// Updates the server's mode.
fn tell(server: Server, mode: List(#(String, Json))) -> Nil {
  let line = json.object(mode) |> json.to_string
  albedo_ports.command(server.port, <<line:utf8, "\n">>)
  let assert "\"ok\"" = read_line(server.port)
  Nil
}

/// Every request the server was sent since the last ask.
fn seen(server: Server) -> List(Request) {
  albedo_ports.command(server.port, <<"\"seen\"\n":utf8>>)
  let request = {
    use method <- decode.field(0, decode.string)
    use path <- decode.field(1, decode.string)
    use headers <- decode.field(2, decode.dict(decode.string, decode.string))
    use body <- decode.field(3, decode.string)
    decode.success(Request(method, path, headers, body))
  }
  let assert Ok(requests) =
    json.parse(read_line(server.port), decode.list(request))
  requests
}

/// Whether the server is sent a request `wanted` holds of within `tries`
/// asks 50 ms apart.
fn seen_until(server: Server, tries: Int, wanted: fn(Request) -> Bool) -> Bool {
  poll.eventually(tries * 50, 50, fn() { list.any(seen(server), wanted) })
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
