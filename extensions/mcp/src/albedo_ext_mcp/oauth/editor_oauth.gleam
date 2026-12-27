//// Sign-ins for the HTTP MCP servers an ACP editor supplies (robot-docs/acp.md).
//// One the editor gives no `Authorization` header signs in as a configured
//// server does, except that its sign-in belongs to the session's workspace
//// and the server's canonical URL (`oauth_store.Editor`): sessions of one
//// workspace whose editor supplies the URL share it, and another workspace
//// signs in for itself. albedo registers itself by Dynamic Client
//// Registration, since ACP has no field for a client of the editor's own.
//// Nothing is written for a server until the user signs in: before that its
//// challenge lives in memory with the overlay. One the editor does give an
//// `Authorization` header never signs in; a 401 says the editor's credentials
//// were refused. The editor's header and env values reach only the server's
//// own requests, never a metadata, registration or token request, and are
//// never written anywhere.

import albedo_ext_mcp/catalog/dispatch
import albedo_ext_mcp/client
import albedo_ext_mcp/oauth
import albedo_ext_mcp/oauth/oauth_discovery as discovery
import albedo_ext_mcp/oauth/oauth_protocol as protocol
import albedo_ext_mcp/oauth/oauth_store.{Editor}
import albedo_ext_mcp/protocol/progress
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/oauth as sdk_oauth
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// What starts every editor server's sign-in provider.
pub const provider_prefix = editor_mcp.sign_in_prefix

/// The loopback port sign-ins listen on first, as `sign_in` does.
const callback_port = 33_418

/// Why an editor server over plain http elsewhere than a loopback address
/// never signs in: its authorization endpoints could be plain http too.
const plain_http = "albedo signs in to a plain-http server only on this machine"

/// The client.Auth for the editor server at `url` in `workspace`, which the
/// editor gave no `Authorization` header. `sent` is everything else the
/// server is sent, which no challenge it answers keeps; `remember` keeps its
/// challenge while it has no sign-in. A server that may not sign in is sent
/// no token, and a 401 or 403 from it keeps nothing and says why.
pub fn auth(
  home: String,
  workspace: String,
  url: String,
  sent: List(String),
  remember: fn(editor_mcp.Challenge) -> Nil,
) -> client.Auth {
  case discovery.default_endpoints_allowed(url) {
    True -> oauth.editor_auth(home, Editor(workspace, url), url, sent, remember)
    False -> client.Auth(fn(_) { Ok(None) }, fn(_, _) { plain_http })
  }
}

/// The client.Auth for an editor server whose `Authorization` header the
/// editor gave: it adds no token, and a 401 or 403 records nothing and says
/// the editor's credentials were refused.
pub fn refused() -> client.Auth {
  client.Auth(fn(_) { Ok(None) }, fn(status, _) {
    "the editor's credentials were refused (HTTP "
    <> int.to_string(status)
    <> "); update them in the editor"
  })
}

/// The sign-in to start for `target`. Its provider is
/// `mcp-editor:<identity>`, the digest `oauth_store.editor_key` names, so no
/// login record names the URL; it is shown as `mcp-editor:<origin>` since
/// the URL's path and query may hold secrets. The URL is bounded and must be
/// one an editor may supply. Only `resolve` uses the network.
pub fn start(
  home: String,
  target: editor_mcp.SignInTarget,
) -> Result(extension.EditorStart, String) {
  let editor_mcp.SignInTarget(workspace:, url:, challenge:) = target
  use <- bool.guard(
    when: bit_array.byte_size(bit_array.from_string(url))
      > editor_mcp.max_url_bytes,
    return: Error(
      "the MCP server URL is longer than "
      <> int.to_string(editor_mcp.max_url_bytes)
      <> " bytes",
    ),
  )
  use <- bool.guard(
    when: !oauth.url_allowed(url),
    return: Error(
      "the MCP server URL must be http or https with a host, without user information or a fragment",
    ),
  )
  // The URL comes from the editor, so plain http authorization endpoints,
  // which a server over plain http may name, are only for a local server.
  use <- bool.guard(
    when: !discovery.default_endpoints_allowed(url),
    return: Error(plain_http),
  )
  let store = Editor(workspace, url)
  use key <- result.try(
    oauth_store.editor_key(store)
    |> result.replace_error("the MCP server URL is invalid"),
  )
  let provider = provider_prefix <> key
  Ok(
    extension.EditorStart(provider, fn() {
      use plan <- result.map(
        network_context.routed(network.Mcp, fn() {
          oauth.discover_with(home, store, challenge)
        }),
      )
      let login =
        sdk_oauth.Login(
          provider,
          origin(url),
          "MCP server from the editor",
          sdk_oauth.Service,
          provider,
          sdk_oauth.Callback("127.0.0.1", callback_port, "/callback", [0]),
          fn(grant) { oauth.authorize(plan, grant) },
          fn(grant, code, _progress) {
            oauth.exchange(plan, grant, code, grant.issuer)
          },
          fn(credential) { account(key, workspace, url, credential) },
          None,
          Some(oauth.issuer(plan)),
        )
      #(
        sdk_oauth.Resolved(login, provider_prefix <> origin(url)),
        fn(creds, credential) { signed_in(creds, key, credential) },
      )
    }),
  )
}

/// The account a stored credential names: one per workspace and canonical
/// server URL.
fn account(
  key: String,
  workspace: String,
  url: String,
  credential: Dynamic,
) -> sdk_oauth.Account {
  let label =
    decode.run(credential, decode.at(["label"], decode.string))
    |> result.unwrap(origin(url))
  sdk_oauth.account(
    provider_prefix <> key,
    progress.one_line(label),
    "MCP server from the editor at "
      <> origin(url)
      <> " for "
      <> progress.one_line(workspace),
    False,
  )
}

/// creds.json with a completed sign-in's credential in place under
/// `mcp_editor`, keeping the registration an earlier sign-in made. The
/// sign-in service calls it under the settings lock.
fn signed_in(
  creds: Dynamic,
  key: String,
  credential: Dynamic,
) -> Result(Dynamic, String) {
  let invalid = "invalid MCP credential store"
  use document <- result.try(object(creds) |> result.replace_error(invalid))
  use entries <- result.try(case dict.get(document, "mcp_editor") {
    Error(Nil) -> Ok(dict.new())
    Ok(value) -> object(value) |> result.replace_error(invalid)
  })
  use credential <- result.try(
    object(credential) |> result.replace_error(invalid),
  )
  let kept =
    dict.get(entries, key)
    |> result.try(object)
    |> result.map(dict.take(_, ["registration"]))
    |> result.unwrap(dict.new())
  use entries <- result.map(oauth_store.put_editor(
    entries,
    key,
    dict.merge(kept, credential),
  ))
  dict.insert(document, "mcp_editor", protocol.to_dynamic(entries))
  |> protocol.to_dynamic
}

fn object(value: Dynamic) -> Result(Dict(String, Dynamic), Nil) {
  decode.run(value, protocol.object_decoder()) |> result.replace_error(Nil)
}

/// Drops the sign-in of the editor server at `url` in `workspace`. True when
/// there was one.
pub fn sign_out(
  home: String,
  workspace: String,
  url: String,
) -> Result(Bool, String) {
  oauth_store.forget_editor(home, Editor(workspace, url))
}

/// Where the stored sign-in of the editor server at `url` in `workspace`
/// stands, its reason and issuer each one bounded line. A server that asks
/// for a sign-in it never had has no stored one: its overlay says so. One
/// that may not sign in has none, and says why.
pub fn status(
  home: String,
  workspace: String,
  url: String,
) -> extension.EditorSignIn {
  use <- bool.guard(
    !discovery.default_endpoints_allowed(url),
    extension.EditorSignInUnavailable(plain_http),
  )
  case oauth_store.record(home, Editor(workspace, url), url) {
    None -> extension.EditorNoSignIn
    Some(record) -> {
      let issuer = protocol.text(record, "issuer") |> option.map(shown)
      case protocol.text(record, "state"), protocol.text(record, "reason") {
        Some("signed_in"), _ -> extension.EditorSignedIn(issuer)
        _, Some(reason) ->
          extension.EditorNeedsSignIn(progress.one_line(reason), issuer)
        _, None ->
          extension.EditorNeedsSignIn("the server asks you to sign in", issuer)
      }
    }
  }
}

/// What a session in `workspace` is told of its editor's servers that need
/// a sign-in: `servers` are each one's name, URL and whether the editor gave
/// it an `Authorization` header. Each line names the server, its origin
/// and, once known, the issuer it signs in at, the workspace the sign-in is
/// for, and how an editor user signs in: `/mcp-sign-in <server>` in the
/// editor. A request to a server whose editor credentials were refused says
/// so instead.
pub fn advice(
  home: String,
  workspace: String,
  servers: List(#(String, String, Bool)),
) -> dispatch.Advice {
  let found =
    dict.from_list(
      list.map(servers, fn(server) { #(server.0, #(server.1, server.2)) }),
    )
  let about = fn(name) {
    let #(url, authorised) =
      dict.get(found, name) |> result.unwrap(#("", False))
    #(introduce(home, workspace, name, url), authorised)
  }
  dispatch.Advice(
    context: fn(name, reason) {
      about(name).0
      <> " needs the user to sign in for this workspace ("
      <> progress.one_line(reason)
      <> "); its tools join once they "
      <> how(name)
      <> "."
    },
    warning: fn(name) {
      about(name).0
      <> " needs you to sign in for "
      <> progress.one_line(workspace)
      <> "; "
      <> how(name)
      <> ", and its tools join the session"
    },
    call: fn(name, reason) {
      case about(name) {
        #(server, False) ->
          server
          <> " needs the user to sign in: "
          <> progress.one_line(reason)
          <> ". The request did not run; ask the user to "
          <> how(name)
          <> "."
        #(server, True) ->
          server
          <> " is unavailable: "
          <> progress.one_line(reason)
          <> ". The request did not run."
      }
    },
  )
}

/// "MCP server 'name' from the editor (origin, signs in at issuer)".
fn introduce(
  home: String,
  workspace: String,
  name: String,
  url: String,
) -> String {
  let issuer = case status(home, workspace, url) {
    extension.EditorNeedsSignIn(issuer: Some(issuer), ..)
    | extension.EditorSignedIn(Some(issuer)) -> ", signs in at " <> issuer
    _ -> ""
  }
  "MCP server '"
  <> progress.one_line(name)
  <> "' from the editor ("
  <> origin(url)
  <> issuer
  <> ")"
}

fn how(name: String) -> String {
  "run /mcp-sign-in " <> progress.one_line(name) <> " in the editor"
}

/// `url`'s scheme, host and port, on one bounded line.
fn origin(url: String) -> String {
  editor_mcp.origin(url) |> option.unwrap("") |> shown
}

fn shown(text: String) -> String {
  progress.one_line(text)
}
