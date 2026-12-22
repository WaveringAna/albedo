//// Sign-ins for HTTP MCP servers that ask for OAuth. The daemon's sign-in
//// service (`oauth_flows`) runs the browser half; `mcp/oauth` discovers the
//// server's authorization server, registers albedo with it, and trades the
//// code for tokens it keeps in creds.json.

import albedo_ext_mcp/oauth as mcp_oauth
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/oauth
import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option, None, Some}
import gleam/result

/// The loopback port sign-ins listen on first, so a registration made for
/// its redirect keeps working; a busy port moves to an ephemeral one, which
/// registers again. A client id configured by hand should be registered for
/// `http://127.0.0.1:33418/callback`.
const callback_port = 33_418

/// The sign-in for `provider` when it names an MCP server as `mcp:<server>`,
/// shown as named.
pub fn resolve(
  home: String,
  provider: String,
) -> Option(Result(oauth.Resolved, String)) {
  case provider {
    "mcp:" <> name ->
      Some(login(home, name) |> result.map(oauth.Resolved(_, provider)))
    _ -> None
  }
}

/// creds.json with a completed sign-in's credential for `provider`'s server
/// in place, keeping the registration an earlier sign-in made and binding a
/// configured client to the issuer it first signed in at.
pub fn keep(
  creds: Dynamic,
  provider: String,
  credential: Dynamic,
) -> Result(Dynamic, String) {
  case provider {
    "mcp:" <> name -> mcp_oauth.signed_in(creds, name, credential)
    _ -> Ok(creds)
  }
}

/// A saved sign-in record with its tokens dropped. What the server asked for
/// and the client it registered stay for the next sign-in.
pub fn signed_out(record: Dynamic) -> Dynamic {
  mcp_oauth.signed_out(record)
}

fn login(home: String, name: String) -> Result(oauth.Login, String) {
  use plan <- result.map(
    network_context.routed(network.Mcp, fn() { mcp_oauth.discover(home, name) }),
  )
  oauth.Login(
    "mcp:" <> name,
    name,
    "MCP server",
    oauth.Service,
    "mcp:" <> name,
    oauth.Callback("127.0.0.1", callback_port, "/callback", [0]),
    fn(grant) { mcp_oauth.authorize(plan, grant) },
    fn(grant, code, _progress) {
      mcp_oauth.exchange(plan, grant, code, grant.issuer)
    },
    fn(credential) { mcp_oauth.account(name, credential) },
    None,
    Some(mcp_oauth.issuer(plan)),
  )
}
