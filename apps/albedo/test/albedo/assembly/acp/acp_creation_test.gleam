//// An ACP creation request (`PUT /sessions/{id}` with kind `acp`), as
//// `http_sessions.create` reads it before anything is committed:
//// robot-docs/acp.md "Ownership and recovery".
////
//// Defects: a creation admitted without a well-formed attachment token, a
//// token kept as itself rather than its digest, and an editor server's
//// literal env or header value reaching the durable creation intent, which
//// the daemon stores and returns as `creation.submitted`. These replaced
//// the creation cases of `e2e/scenarios/clients/acp_daemon_test.py`; one creation stays in
//// its ownership sweep, which shows the marker the guards read.

import albedo/assembly/acp/acp
import albedo/http/http_api
import albedo/session/session/creation
import albedo/support/scratch
import albedo_sdk/editor_mcp
import albedo_sdk/http_api as sdk_http_api
import gleam/bit_array
import gleam/http/request
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// 32 bytes, unpadded base64url, as the adapter generates.
const token = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

const secret = "editor-literal-secret"

fn request_with(
  header: option.Option(String),
  body: json.Json,
) -> request.Request(BitArray) {
  let req =
    request.new()
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(json.to_string(body)))
  case header {
    Some(value) -> request.set_header(req, "albedo-attachment-token", value)
    None -> req
  }
}

fn code(outcome: Result(a, sdk_http_api.Failure)) -> String {
  case outcome {
    Ok(_) -> "ok"
    Error(failure) -> failure.code
  }
}

pub fn creation_requires_a_well_formed_token_and_keeps_its_digest_test() -> Nil {
  let body = json.object([])
  assert code(http_api.require_attachment_token(request_with(None, body)))
    == "attachment_token_required"
  let assert Ok(acp.Digest(digest)) =
    http_api.require_attachment_token(request_with(Some(token), body))
  let assert Ok(raw) = bit_array.base64_url_decode(token)
  assert digest != raw && digest != bit_array.from_string(token)
  list.each(
    [
      token <> "=",
      string.drop_end(token, 2),
      bit_array.base64_url_encode(<<raw:bits, 0>>, False),
      bit_array.base64_url_encode(bit_array.slice(raw, 0, 31) |> unwrap, False),
      "/" <> string.drop_start(token, 1),
      "",
      token <> " ",
    ],
    fn(malformed) {
      assert code(
          http_api.require_attachment_token(request_with(Some(malformed), body)),
        )
        == "invalid_request"
    },
  )
}

pub fn creation_intent_carries_server_identities_never_their_values_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let stdio =
    json.object([
      #("name", json.string("local")),
      #("command", json.string("/bin/server")),
      #("args", json.array(["--flag"], json.string)),
      #(
        "env",
        json.preprocessed_array([
          json.object([
            #("name", json.string("TOKEN")),
            #("value", json.string(secret)),
          ]),
        ]),
      ),
    ])
  let remote =
    json.object([
      #("name", json.string("remote")),
      #("type", json.string("http")),
      #("url", json.string("https://example.test/mcp")),
      #(
        "headers",
        json.preprocessed_array([
          json.object([
            #("name", json.string("Authorization")),
            #("value", json.string(secret)),
          ]),
        ]),
      ),
    ])
  let body = fn(servers) {
    json.object([
      #("kind", json.string("acp")),
      #("workspace", json.string("/work")),
      #("mcp_servers", json.preprocessed_array(servers)),
    ])
  }
  let assert Ok(creation.AcpSession("/work", [], [])) =
    http_api.creation(request_with(Some(token), body([])))
  creation.encode(creation.AcpSession("/work", [], []))
  |> json.to_string
  |> should_be("{\"kind\":\"acp\",\"workspace\":\"/work\",\"mcp_servers\":[]}")

  let assert Ok(creation.AcpSession("/work", servers, [])) =
    http_api.creation(request_with(Some(token), body([stdio, remote])))
  let assert [editor_mcp.McpServer(..), editor_mcp.HttpServer(..)] = servers
  let assert Ok(identities) = acp.identities(home, servers)
  let encoded =
    creation.encode(creation.AcpSession("/work", servers, identities))
    |> json.to_string
  assert !string.contains(encoded, secret)
  assert string.contains(encoded, "\"name\":\"local\"")
  assert string.contains(encoded, "\"name\":\"remote\"")
  // The identity is a fingerprint of the value: a changed secret is a
  // different intent, so a resend with other credentials conflicts.
  let assert Ok(changed) =
    acp.identities(home, [
      editor_mcp.McpServer("local", "/bin/server", ["--flag"], [
        editor_mcp.EnvVariable("TOKEN", secret <> "-changed"),
      ]),
    ])
  let assert [first, ..] = identities
  assert changed != [first]
  // Fields outside the ACP creation are refused, not ignored.
  let extra =
    json.object([
      #("kind", json.string("acp")),
      #("workspace", json.string("/work")),
      #("mcp_servers", json.preprocessed_array([])),
      #("model", json.string("m")),
    ])
  assert code(http_api.creation(request_with(Some(token), extra)))
    == "invalid_request"
  scratch.cleanup(home)
}

/// An editor's HTTP server URL is bounded at creation as at sign-in, by
/// `editor_mcp.max_url_bytes`, so no server attaches whose sign-in could
/// never start for its length.
pub fn an_editor_server_url_has_one_bound_test() -> Nil {
  let attach = fn(length) {
    let url = "https://example.test/" <> string.repeat("a", length - 21)
    let server =
      json.object([
        #("name", json.string("remote")),
        #("type", json.string("http")),
        #("url", json.string(url)),
        #("headers", json.preprocessed_array([])),
      ])
    http_api.creation(request_with(
      Some(token),
      json.object([
        #("kind", json.string("acp")),
        #("workspace", json.string("/work")),
        #("mcp_servers", json.preprocessed_array([server])),
      ]),
    ))
  }
  let assert Ok(_) = attach(editor_mcp.max_url_bytes)
  assert code(attach(editor_mcp.max_url_bytes + 1)) == "invalid_request"
}

fn unwrap(bytes: Result(BitArray, Nil)) -> BitArray {
  let assert Ok(bytes) = bytes
  bytes
}

fn should_be(actual: String, expected: String) -> Nil {
  assert actual == expected
}
