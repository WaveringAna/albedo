// MCP URL validation blocks embedded credentials and unsupported schemes even on trusted networks,
// server fingerprinting ignores volatile fields and rejects non-object inputs,
// the `oauth` setting controls validation and HTTP transport auth, a
// transport that cannot be built says what it lacks, and what a server is
// sent is known so its errors can leave it out.
import albedo_bytes/term
import albedo_ext_mcp/client
import albedo_ext_mcp/configuration/settings_patch
import albedo_ext_mcp/oauth as mcp_oauth
import albedo_ext_mcp/servers/servers
import albedo_file
import albedo_property
import albedo_sdk/settings/patch
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import qcheck

fn input(source: String) -> Dynamic {
  let assert Ok(value) = json.parse(source, decode.dynamic)
  value
}

fn saved(source: String) -> Result(Nil, String) {
  servers.validate_settings("fake", Some(input(source)), input("{}"))
}

fn allowed(url: String) -> Bool {
  servers.url_allowed(url)
}

pub fn mcp_http_trusted_network_test() -> Nil {
  allowed("http://100.64.0.19:8787/mcp") |> should.be_true
  allowed("http://nas.lan:8787/mcp") |> should.be_true
  allowed("https://mcp.example.com/mcp") |> should.be_true
  allowed("HTTPS://mcp.example.com/mcp") |> should.be_true
  allowed("http://127.0.0.1:8787/mcp") |> should.be_true
}

pub fn mcp_url_rejects_embedded_credentials_and_invalid_schemes_test() -> Nil {
  allowed("http://user:secret@nas.lan/mcp") |> should.be_false
  allowed("http://nas.lan/mcp#fragment") |> should.be_false
  allowed("file:///tmp/server") |> should.be_false
  allowed("http:///missing-host") |> should.be_false
}

/// A path that a server, or a proxy in front of it, may resolve to another
/// path than the one a sign-in's resource covers (RFC 9728 section 3.3) is
/// in no server URL: a `.` or `..` segment, also before a `;` parameter;
/// a percent-encoded dot, slash or backslash in any case; a backslash; or
/// an encoded percent, which a second decoding turns into one of those.
/// Dots elsewhere in a segment, a `;` after other text, or anything in the
/// query, are ordinary.
pub fn mcp_url_has_no_dot_segment_test() -> Nil {
  let refused = [
    "https://shared.example/victim/../attacker", "https://shared.example/a/./b",
    "https://shared.example/..", "https://shared.example/.",
    "https://shared.example/victim/..", "https://shared.example/a/%2e%2e/b",
    "https://shared.example/a/%2E%2e/b", "https://shared.example/a/.%2E/b",
    "https://shared.example/a/%2e/b", "HTTPS://shared.example/A/%2E%2E",
    "https://shared.example/a%2eb", "https://shared.example/team/..;/other",
    "https://shared.example/team/.;/other",
    "https://shared.example/team/..;x=1/b",
    "https://shared.example/team/..%2fother", "https://shared.example/team/%2F",
    "https://shared.example/team/..%5cother", "https://shared.example/team/%5C",
    "https://shared.example/team/%252e%252e/other",
    "https://shared.example/a%25b",
  ]
  let kept = [
    "https://shared.example/a/.well-known/b", "https://shared.example/a/..b",
    "https://shared.example/a/b.", "https://shared.example/a;..",
    "https://shared.example/a/...", "https://shared.example/a?next=../b",
    "https://shared.example/a?x=%2e%2e%2f", "https://shared.example/a%20b",
    "https://shared.example/",
  ]
  list.filter(refused, allowed) |> should.equal([])
  list.filter(kept, fn(url) { !allowed(url) }) |> should.equal([])
}

/// A saved server whose URL albedo no longer opens stays a saved server: its
/// definition is valid, so it can be listed, disabled, signed out and
/// removed; opening it says what is wrong with the URL; and a settings
/// change that sets such a URL is refused with that reason.
pub fn a_saved_url_albedo_no_longer_opens_stays_manageable_test() -> Nil {
  let empty = obj([])
  let saved =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/v1/../v2/mcp")),
    ])
  assert servers.validate_settings("docs", Some(saved), empty) == Ok(Nil)
  assert servers.transport("docs", saved, empty)
    |> result.map_error(fn(reason) { reason == mcp_oauth.url_refusal })
    == Error(True)
  let signed_out = fn(record) { record }
  let assert Ok(#(disabled, _)) =
    settings_patch.server(
      obj([#("enabled", dynamic.bool(False))]),
      saved,
      empty,
      signed_out,
    )
  assert servers.validate_settings(
      "docs",
      Some(patch.dynamic_of(disabled)),
      empty,
    )
    == Ok(Nil)
  assert settings_patch.server(
      obj([#("url", dynamic.string("https://mcp.example/a/%2e%2e/b"))]),
      obj([
        #("type", dynamic.string("http")),
        #("url", dynamic.string("https://mcp.example/mcp")),
      ]),
      empty,
      signed_out,
    )
    == Error(#(400, "invalid_request", mcp_oauth.url_refusal))
}

fn obj(fields: List(#(String, Dynamic))) -> Dynamic {
  fields
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

fn non_object_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("not-a-map")), [
    qcheck.return(dynamic.int(7)),
    qcheck.return(dynamic.bool(False)),
    qcheck.return(dynamic.nil()),
    qcheck.return(dynamic.list([dynamic.string("item")])),
  ])
}

pub fn fingerprint_ignores_volatile_fields_and_rejects_non_objects_test() -> Nil {
  let base_config =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  let with_tools =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("tools", dynamic.list([dynamic.string("a")])),
    ])
  let base_secrets = obj([#("bearerToken", dynamic.string("tok"))])
  let with_oauth =
    obj([
      #("bearerToken", dynamic.string("tok")),
      #("oauth", obj([#("access", dynamic.string("fresh"))])),
    ])

  let assert Ok(fp) = servers.fingerprint(base_config, base_secrets)
  assert servers.fingerprint(with_tools, with_oauth) == Ok(fp)
  let changed =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/other")),
    ])
  let assert Ok(other_fp) = servers.fingerprint(changed, base_secrets)
  assert other_fp != fp

  use bad <- albedo_property.run(20, non_object_generator())
  assert servers.fingerprint(bad, base_secrets)
    == Error("MCP server entry must be an object")
  assert servers.fingerprint(base_config, bad)
    == Error("MCP server entry must be an object")
  assert servers.fingerprint(bad, bad)
    == Error("MCP server entry must be an object")
}

fn non_bool_generator() -> qcheck.Generator(Dynamic) {
  qcheck.from_generators(qcheck.return(dynamic.string("false")), [
    qcheck.return(dynamic.string("true")),
    qcheck.return(dynamic.int(0)),
    qcheck.return(dynamic.int(1)),
    qcheck.return(term.json_null()),
    qcheck.return(dynamic.list([dynamic.bool(False)])),
    qcheck.return(obj([#("oauth", dynamic.bool(False))])),
  ])
}

pub fn oauth_validation_and_transport_auth_test() -> Nil {
  let empty = obj([])
  let http_default =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  let http_on =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", dynamic.bool(True)),
    ])
  let http_off =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", dynamic.bool(False)),
    ])
  let stdio_default =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
    ])
  let stdio_on =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", dynamic.bool(True)),
    ])
  let stdio_off =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", dynamic.bool(False)),
    ])

  assert servers.validate_settings("web", Some(http_default), empty) == Ok(Nil)
  assert servers.validate_settings("web", Some(http_on), empty) == Ok(Nil)
  assert servers.validate_settings("web", Some(http_off), empty) == Ok(Nil)
  assert servers.validate_settings(
      "web",
      Some(input(
        "{\"type\":\"http\",\"url\":\"https://mcp.example/mcp\",\"oauth\":false,\"protocolVersion\":\"2025-03-26\"}",
      )),
      empty,
    )
    |> result.is_error
  assert servers.validate_settings("local", Some(stdio_default), empty)
    == Ok(Nil)
  assert servers.validate_settings("local", Some(stdio_on), empty) == Ok(Nil)
  assert servers.validate_settings(
      "local",
      Some(input(
        "{\"type\":\"stdio\",\"command\":\"mcp-server\",\"protocolVersion\":\"2025-03-26\"}",
      )),
      empty,
    )
    |> result.is_error
  let assert Error(_) =
    servers.validate_settings("local", Some(stdio_off), empty)

  let assert Ok(client.Http("https://mcp.example/mcp", [], Some(_))) =
    servers.transport("web", http_default, empty)
  let assert Ok(client.Http("https://mcp.example/mcp", [], Some(_))) =
    servers.transport("web", http_on, empty)
  let assert Ok(client.Http("https://mcp.example/mcp", [], None)) =
    servers.transport("web", http_off, empty)

  use bad <- albedo_property.run(20, non_bool_generator())
  let bad_http =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
      #("oauth", bad),
    ])
  let bad_stdio =
    obj([
      #("type", dynamic.string("stdio")),
      #("command", dynamic.string("mcp-server")),
      #("oauth", bad),
    ])
  let assert Error(_) = servers.validate_settings("web", Some(bad_http), empty)
  let assert Error(_) =
    servers.validate_settings("local", Some(bad_stdio), empty)
  Nil
}

/// A server's settings may pin only a protocol version whose servers sign
/// in at their origin; any other value is refused.
pub fn only_an_origin_sign_in_version_can_be_pinned_test() -> Nil {
  let pinned = fn(version) {
    servers.validate_settings(
      "web",
      Some(
        obj([
          #("type", dynamic.string("http")),
          #("url", dynamic.string("https://mcp.example/mcp")),
          #("protocolVersion", version),
        ]),
      ),
      obj([]),
    )
    == Ok(Nil)
  }
  assert pinned(dynamic.string("2025-03-26"))
  assert pinned(dynamic.string("2024-11-05"))
  assert pinned(term.json_null())
  list.each(
    [
      dynamic.string("2026-07-28"),
      dynamic.string("2025-11-25"),
      dynamic.string(""),
      dynamic.int(20_250_326),
    ],
    fn(version) {
      assert !pinned(version)
    },
  )
}

/// A configured client's issuer, when saved, is an http(s) URL with a host,
/// the only kind an authorization server's issuer can be.
pub fn a_configured_client_issuer_must_be_a_url_test() -> Nil {
  let http =
    obj([
      #("type", dynamic.string("http")),
      #("url", dynamic.string("https://mcp.example/mcp")),
    ])
  let client = fn(issuer) {
    let bound = case issuer {
      Some(issuer) -> [#("issuer", issuer)]
      None -> []
    }
    obj([
      #("oauthClient", obj([#("clientId", dynamic.string("cid")), ..bound])),
    ])
  }
  let accepted = fn(issuer) {
    servers.validate_settings("web", Some(http), client(issuer)) == Ok(Nil)
  }
  assert accepted(None)
  assert accepted(Some(dynamic.string("https://auth.example")))
  assert accepted(Some(dynamic.string("http://auth.lan/tenant")))
  list.each(
    [
      dynamic.string(""),
      dynamic.string("auth.example"),
      dynamic.string("file:///issuer"),
      dynamic.string("https://user:secret@auth.example"),
      term.json_null(),
      dynamic.int(1),
    ],
    fn(issuer) {
      assert !accepted(Some(issuer))
    },
  )
}

/// A socket server names a path instead of a program or a URL.
pub fn mcp_socket_server_is_valid_and_builds_a_socket_transport_test() -> Nil {
  let server = config("{\"type\":\"socket\",\"socket\":\"/tmp/albedo.sock\"}")
  let secrets = dynamic.properties([])
  servers.validate_settings("local", Some(server), secrets)
  |> should.equal(Ok(Nil))
  servers.transport("local", server, secrets)
  |> should.equal(Ok(client.Socket("/tmp/albedo.sock")))
}

/// One entry names one transport, and a socket path is an absolute path
/// within `sun_path`.
pub fn mcp_socket_validation_refuses_a_second_transport_and_bad_paths_test() -> Nil {
  let secrets = dynamic.properties([])
  let refused = fn(text: String) {
    servers.validate_settings("mixed", Some(config(text)), secrets)
    |> result.is_error
    |> should.be_true
  }
  refused("{\"type\":\"stdio\",\"command\":\"npx\",\"socket\":\"/tmp/a.sock\"}")
  refused(
    "{\"type\":\"socket\",\"socket\":\"/tmp/a.sock\",\"command\":\"npx\"}",
  )
  refused(
    "{\"type\":\"http\",\"url\":\"https://mcp.example.com/mcp\",\"socket\":\"/tmp/a.sock\"}",
  )
  refused(
    "{\"type\":\"socket\",\"socket\":\"/tmp/a.sock\",\"url\":\"https://mcp.example.com/mcp\"}",
  )
  refused("{\"type\":\"socket\",\"socket\":\"tmp/a.sock\"}")
  refused("{\"type\":\"socket\",\"socket\":\"\"}")
  refused("{\"type\":\"socket\"}")

  servers.socket_allowed("/" <> string.repeat("a", 102)) |> should.be_true
  servers.socket_allowed("/" <> string.repeat("a", 103)) |> should.be_false
  servers.socket_allowed("/tmp/albedo\u{0}.sock") |> should.be_false
}

/// A saved catalogue is not trusted for a different socket.
pub fn mcp_fingerprint_changes_with_the_socket_path_test() -> Nil {
  let secrets = dynamic.properties([])
  let first =
    servers.fingerprint(
      config("{\"type\":\"socket\",\"socket\":\"/tmp/a.sock\"}"),
      secrets,
    )
  servers.fingerprint(
    config("{\"type\":\"socket\",\"socket\":\"/tmp/a.sock\"}"),
    secrets,
  )
  |> should.equal(first)
  servers.fingerprint(
    config("{\"type\":\"socket\",\"socket\":\"/tmp/b.sock\"}"),
    secrets,
  )
  |> should.not_equal(first)
}

fn config(text: String) -> Dynamic {
  let assert Ok(config) = json.parse(text, decode.dynamic)
  config
}

/// The protocol version pin only chooses where a sign-in looks; the client
/// offers its own versions whatever it says, so setting, changing or clearing
/// it keeps the saved catalogue.
pub fn the_protocol_version_pin_is_left_out_of_the_fingerprint_test() -> Nil {
  let entry = fn(pin) {
    input(
      "{\"type\":\"http\",\"url\":\"https://example.com/mcp\"" <> pin <> "}",
    )
  }
  let plain = servers.fingerprint(entry(""), input("{}"))
  assert servers.fingerprint(
      entry(",\"protocolVersion\":\"2025-03-26\""),
      input("{}"),
    )
    == plain
  assert servers.fingerprint(
      entry(",\"protocolVersion\":\"2024-11-05\""),
      input("{}"),
    )
    == plain
}

/// The channel flag asks for a listener that keeps a connection of its own,
/// not for a different catalogue, so it must not invalidate a saved one.
pub fn the_channel_flag_is_left_out_of_the_fingerprint_test() -> Nil {
  let plain = input("{\"type\":\"http\",\"url\":\"https://example.com/mcp\"}")
  let asking =
    input(
      "{\"type\":\"http\",\"url\":\"https://example.com/mcp\",\"channel\":true}",
    )
  servers.fingerprint(plain, input("{}"))
  |> should.equal(servers.fingerprint(asking, input("{}")))
  // Anything else that changes the server does change it.
  servers.fingerprint(plain, input("{}"))
  |> should.not_equal(servers.fingerprint(
    input("{\"type\":\"http\",\"url\":\"https://other.example.com/mcp\"}"),
    input("{}"),
  ))
}

pub fn the_channel_flag_must_be_a_bool_test() -> Nil {
  saved("{\"type\":\"http\",\"url\":\"https://example.com/mcp\"}")
  |> should.be_ok
  saved(
    "{\"type\":\"http\",\"url\":\"https://example.com/mcp\",\"channel\":true}",
  )
  |> should.be_ok
  saved(
    "{\"type\":\"http\",\"url\":\"https://example.com/mcp\",\"channel\":false}",
  )
  |> should.be_ok
  saved(
    "{\"type\":\"http\",\"url\":\"https://example.com/mcp\",\"channel\":\"yes\"}",
  )
  |> should.equal(Error(
    "invalid MCP name, transport references, or credentials",
  ))
  Nil
}

pub fn nullable_ceiling_and_nonempty_client_id_are_validated_consistently_test() -> Nil {
  assert saved(
      "{\"type\":\"stdio\",\"command\":\"server\",\"maxCallTimeoutMs\":null}",
    )
    == Ok(Nil)
  let client = obj([#("oauthClient", obj([#("clientId", dynamic.string(""))]))])
  assert result.is_error(servers.validate_settings(
    "web",
    Some(input("{\"type\":\"http\",\"url\":\"https://example.com/mcp\"}")),
    client,
  ))
}

/// A saved server's ceiling is accepted exactly when it is whole milliseconds
/// up to an hour and no shorter than the call timeout, whose default is a
/// minute; a server without one runs calls for at most the default hour.
pub fn a_call_ceiling_is_accepted_only_when_it_covers_the_call_timeout_test() -> Nil {
  let millis =
    qcheck.from_generators(qcheck.bounded_int(-5, 3_600_005), [
      qcheck.bounded_int(59_990, 60_010),
    ])
  let call =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.bounded_int(1, 3_600_000) |> qcheck.map(Some),
    ])
  use #(ceiling, call) <- albedo_property.run(200, qcheck.tuple2(millis, call))
  let call_field = case call {
    Some(ms) -> ",\"callTimeoutMs\":" <> int.to_string(ms)
    None -> ""
  }
  let config =
    "{\"type\":\"stdio\",\"command\":\"server\",\"maxCallTimeoutMs\":"
    <> int.to_string(ceiling)
    <> call_field
    <> "}"
  let covers = ceiling >= option.unwrap(call, 60_000)
  let expected = ceiling >= 1 && ceiling <= 3_600_000 && covers
  assert result.is_ok(saved(config)) == expected
  case expected {
    True -> {
      assert servers.call_ceiling(input(config)) == ceiling
    }
    False -> Nil
  }
}

pub fn a_server_without_a_ceiling_runs_calls_for_at_most_an_hour_test() -> Nil {
  let config = "{\"type\":\"stdio\",\"command\":\"server\"}"
  assert saved(config) == Ok(Nil)
  assert servers.call_ceiling(input(config)) == 3_600_000
}

/// A definition that cannot start on this host says what it lacks, so the
/// user sees the command or the variable instead of "unavailable".
pub fn a_transport_that_cannot_be_built_names_what_is_missing_test() -> Nil {
  let command = "albedo-test-no-such-command"
  let assert Error(reason) =
    servers.transport(
      "s",
      input("{\"type\": \"stdio\", \"command\": \"" <> command <> "\"}"),
      input("{}"),
    )
  assert string.contains(reason, command)
  let variable = "ALBEDO_TEST_UNSET_VARIABLE"
  let assert Error(reason) =
    servers.transport(
      "s",
      input(
        "{\"type\": \"http\", \"url\": \"https://mcp.example/mcp\", \"headers\": {\"X-Key\": {\"env\": \""
        <> variable
        <> "\"}}}",
      ),
      input("{}"),
    )
  assert string.contains(reason, variable)
}

/// What a server is sent, for its errors to leave out: secret and public
/// header values with the token after a bearer header's scheme, however
/// spaced, environment values, and the URL's query values as written and
/// decoded, one that does not decode keeping the rest.
pub fn what_a_server_is_sent_includes_its_credentials_test() -> Nil {
  let http =
    input(
      "{\"type\": \"http\", \"url\": \"https://mcp.example/mcp?key=query%2Bsecret&bad=%ZZ&plain=plain-secret\", \"headers\": {\"X-Team\": \"team-name\", \"X-Auth\": \"Token\\t\\ttab-secret\"}}",
    )
  let sent =
    servers.sent(
      http,
      input(
        "{\"bearerToken\": \"token-secret\", \"headers\": {\"X-Key\": \"header-secret\"}}",
      ),
    )
  assert list.all(
    [
      "token-secret", "header-secret", "team-name", "tab-secret",
      "query%2Bsecret", "query+secret", "%ZZ", "plain-secret",
    ],
    list.contains(sent, _),
  )
  assert !list.contains(sent, "Bearer")
  let stdio = input("{\"type\": \"stdio\", \"command\": \"true\"}")
  assert list.contains(
    servers.sent(stdio, input("{\"env\": {\"API_KEY\": \"env-secret\"}}")),
    "env-secret",
  )
}

/// A header value with a carriage return could not be sent, so it is not
/// saved.
pub fn a_header_value_that_breaks_a_line_is_refused_test() -> Nil {
  assert saved(
      "{\"type\": \"http\", \"url\": \"https://mcp.example/mcp\", \"headers\": {\"X-Key\": \"a\\rb\"}}",
    )
    |> result.is_error
}

/// A command given as a path is looked for as one, and a file without an
/// execute bit cannot start.
pub fn a_command_path_that_cannot_run_says_why_test() -> Nil {
  let assert Error(reason) =
    servers.transport(
      "s",
      input("{\"type\": \"stdio\", \"command\": \"./albedo-test-missing\"}"),
      input("{}"),
    )
  assert reason == "the command ./albedo-test-missing was not found"
  let path =
    "/tmp/albedo-mcp-not-executable-"
    <> int.to_string(int.random(1_000_000_000))
  let assert Ok(Nil) = albedo_file.write(path, <<"#!/bin/sh\n":utf8>>)
  let built =
    servers.transport(
      "s",
      input("{\"type\": \"stdio\", \"command\": \"" <> path <> "\"}"),
      input("{}"),
    )
  albedo_file.delete(path)
  assert built == Error("the command " <> path <> " is not executable")
}

/// An editor's literal header and environment values travel in the secrets
/// record, not the definition, and are among what an error about its server
/// must not repeat.
pub fn an_editors_literal_values_are_withheld_from_errors_test() -> Nil {
  let local =
    "{\"name\":\"local\",\"command\":\"/bin/cat\",\"args\":[],\"env\":[{\"name\":\"TOKEN\",\"value\":\"env-secret-value\"}]}"
  let remote =
    "{\"name\":\"remote\",\"url\":\"https://example.com/mcp?key=query\",\"headers\":[{\"name\":\"Authorization\",\"value\":\"Bearer header-secret-value\"}]}"
  let overlay = "[" <> local <> "," <> remote <> "]"
  let assert Ok(candidates) = servers.overlay_candidates(overlay, "/tmp")
  let sent =
    list.flat_map(candidates, fn(candidate) {
      servers.sent(candidate.1, candidate.2)
    })
  assert list.contains(sent, "env-secret-value")
  assert list.contains(sent, "Bearer header-secret-value")
  assert list.contains(sent, "header-secret-value")
  assert list.contains(sent, "query")
}

/// Converting a decoded `Server` directly to `Dynamic` preserves the exact
/// fingerprint produced by the previous JSON encode/decode round-trip.
pub fn server_to_dynamic_preserves_json_fingerprint_test() -> Nil {
  let samples = [
    "{\"type\":\"stdio\",\"command\":\"mcp\",\"args\":[\"--flag\"],\"cwd\":null,\"env\":{\"A\":\"1\",\"B\":{\"env\":\"HOME\"}},\"enabled\":true,\"disabledTools\":[\"x\"],\"channel\":false,\"startupTimeoutMs\":20000,\"callTimeoutMs\":60000}",
    "{\"type\":\"http\",\"url\":\"https://mcp.example/mcp\",\"headers\":{\"X-A\":\"1\",\"X-B\":{\"env\":\"TOKEN\"}},\"bearerTokenEnvVar\":null,\"oauth\":true,\"enabled\":true,\"enabledTools\":[\"echo\"],\"disabledTools\":[],\"channel\":true,\"startupTimeoutMs\":10000,\"callTimeoutMs\":30000,\"maxCallTimeoutMs\":120000}",
    "{\"type\":\"socket\",\"socket\":\"/tmp/mcp.sock\",\"enabled\":true,\"disabledTools\":[],\"channel\":false,\"startupTimeoutMs\":20000,\"callTimeoutMs\":60000}",
  ]
  let empty = input("{}")
  list.each(samples, fn(raw) {
    let parsed = input(raw)
    let assert Ok(server) = decode.run(parsed, servers.server_decoder())
    assert servers.fingerprint(servers.to_dynamic(server), empty)
      == servers.fingerprint(parsed, empty)
  })
}
