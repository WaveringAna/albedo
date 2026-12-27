//// Where a server's sign-in may send the daemon: never into a more private
//// zone than the server's own. A public server names only public
//// addresses; one on a private network, a LAN or a tailnet, private ones
//// too; only one on this machine names loopback; and link-local or another
//// special-purpose address only the server's own host. Judged by the
//// address a direct connection reached and, through a proxy, by the host
//// alone. Defects: a public server reaching a private network, this
//// machine or cloud metadata, or a private server refused its own network.

import albedo_ext_mcp/oauth/oauth_targets as targets
import albedo_http
import albedo_http/address
import albedo_http/route
import albedo_sdk/network_context
import gleam/list
import gleam/option.{Some}
import gleam/uri

const public = "https://93.184.215.14/mcp"

const lan = "http://10.0.0.30:8080/mcp"

const tailnet = "http://100.101.102.103/mcp"

const tailnet6 = "http://[fd7a:115c:a1e0::1]/mcp"

const loopback = "http://127.0.0.1:3000/mcp"

const localhost = "http://localhost:3000/mcp"

const link_local = "http://169.254.10.1/mcp"

/// Each server, a URL it names, and whether it may.
const table = [
  #(public, "https://8.8.8.8/token", True),
  #(public, "https://93.184.215.14:8443/token", True),
  #(public, "http://10.0.0.31/as", False),
  #(public, "http://100.64.0.1/as", False),
  #(public, "http://[fd00::1]/as", False),
  #(public, "http://127.0.0.1:6379/", False),
  #(public, "http://localhost:6379/", False),
  #(public, "http://admin.localhost/", False),
  #(public, "http://169.254.169.254/latest/meta-data/", False),
  #(public, "http://[fe80::1]/", False),
  #(public, "http://0x7f.1:6379/", False),
  #(public, "http://[::ffff:10.0.0.1]/", False),
  #(lan, "https://8.8.8.8/token", True),
  #(lan, "http://10.0.0.31:8443/as", True),
  #(lan, "http://192.168.1.2/as", True),
  #(lan, "http://100.64.0.1/as", True),
  #(lan, "http://[fd00::1]/as", True),
  #(lan, "http://10.0.0.30:9000/as", True),
  #(lan, "http://127.0.0.1:9000/as", False),
  #(lan, "http://localhost:9000/as", False),
  #(lan, "http://169.254.169.254/", False),
  #(tailnet, "http://100.101.102.104/as", True),
  #(tailnet, "http://10.0.0.31/as", True),
  #(tailnet, "http://127.0.0.1/as", False),
  #(tailnet, "http://169.254.169.254/", False),
  #(tailnet6, "http://[fd7a:115c:a1e0::2]/as", True),
  #(tailnet6, "http://[::1]/as", False),
  #(loopback, "http://127.0.0.1:9000/as", True),
  #(loopback, "http://localhost:9000/as", True),
  #(loopback, "http://[::1]:9000/as", True),
  #(loopback, "http://10.0.0.31/as", True),
  #(loopback, "https://8.8.8.8/as", True),
  #(loopback, "http://169.254.169.254/", False),
  #(localhost, "http://127.0.0.1:9000/as", True),
  #(link_local, "http://169.254.10.1:9000/as", True),
  #(link_local, "http://169.254.10.2/as", False),
  #(link_local, "http://10.0.0.31/as", False),
  #(public, "not a url", False),
]

pub fn a_server_names_nothing_more_private_than_itself_test() -> Nil {
  let wrong =
    list.filter(table, fn(row) {
      let #(server, url, expected) = row
      targets.allowed(targets.server(server), url) != expected
    })
  assert wrong == []
}

/// The connected address decides, as the literal host does: a name the
/// server named may resolve anywhere its zone allows. Through a proxy the
/// host alone decides.
pub fn a_request_is_admitted_by_the_address_it_reached_test() -> Nil {
  let wrong =
    list.filter(table, fn(row) {
      let #(server, url, expected) = row
      case host(url), host(server) {
        Ok(named), Ok(home) if named != home ->
          case address.parse(named) {
            Ok(reached) ->
              admitted(
                server,
                "https://as.example/x",
                albedo_http.Reached(reached),
              )
              != expected
            Error(Nil) -> False
          }
        _, _ -> False
      }
    })
  assert wrong == []
  let named = "https://as.example/token"
  assert admitted(public, named, albedo_http.Proxied)
  assert !admitted(public, "http://127.0.0.1/token", albedo_http.Proxied)
  assert targets.admission(targets.server(public), "http://127.0.0.1/token")(
      albedo_http.Proxied,
    )
    == Error(targets.refusal)
}

/// A request to the server's own host reaches an address its zone may name,
/// or one that host resolved to when the sign-in started when every address
/// it resolved to is in that address's zone: the server can neither rebind
/// its own name into a more private zone nor publish a more private address
/// beside its public one.
pub fn the_servers_own_name_cannot_be_rebound_test() -> Nil {
  let assert Ok(own) = address.parse("93.184.215.14")
  let server = targets.resolved("https://evil.example/mcp", [own])
  let check = targets.admission(server, "https://evil.example:8080/token")
  let reached = fn(literal) {
    let assert Ok(reached) = address.parse(literal)
    check(albedo_http.Reached(reached))
  }
  assert reached("93.184.215.14") == Ok(Nil)
  assert reached("8.8.8.8") == Ok(Nil)
  assert reached("169.254.169.254") == Error(targets.refusal)
  assert reached("127.0.0.1") == Error(targets.refusal)
  assert reached("10.0.0.1") == Error(targets.refusal)
  // Its own name resolving into several zones reaches only what the
  // widest may name.
  let assert Ok(metadata) = address.parse("169.254.169.254")
  let assert Ok(loopback) = address.parse("127.0.0.1")
  let mixed =
    targets.resolved("https://evil.example/mcp", [own, metadata, loopback])
  let check = targets.admission(mixed, "https://evil.example/token")
  assert check(albedo_http.Reached(own)) == Ok(Nil)
  assert check(albedo_http.Reached(metadata)) == Error(targets.refusal)
  assert check(albedo_http.Reached(loopback)) == Error(targets.refusal)
  // A server on this machine keeps its own addresses, special or not.
  let assert Ok(link) = address.parse("169.254.10.1")
  let local = targets.resolved("http://box.example/mcp", [link])
  assert targets.admission(local, "http://box.example:9000/as")(
      albedo_http.Reached(link),
    )
    == Ok(Nil)
}

/// A trailing dot names the same host: `localhost.` is this machine.
pub fn a_trailing_dot_names_the_same_host_test() -> Nil {
  let public = targets.server(public)
  assert !targets.allowed(public, "https://localhost./token")
  assert !targets.allowed(public, "https://app.localhost./token")
  assert targets.admission(public, "https://localhost./token")(
      albedo_http.Proxied,
    )
    == Error(targets.refusal)
  let local = targets.server("http://localhost./mcp")
  assert targets.allowed(local, "http://127.0.0.1:9000/as")
  assert targets.allowed(local, "http://localhost:9000/as")
}

/// Through a proxy that resolves names itself, nothing is resolved here: a
/// literal host is in its own zone, `localhost` on this machine, and any
/// other name public.
pub fn a_resolving_proxy_decides_by_literals_test() -> Nil {
  use <- network_context.with_route(route.Proxy(
    route.Socks5h,
    "127.0.0.1",
    1080,
  ))
  let lan = targets.server(lan)
  assert targets.allowed(lan, "http://10.0.0.31/as")
  let named = targets.server("http://mcp.corp.internal/mcp")
  assert !targets.allowed(named, "http://10.0.0.31/as")
  assert targets.allowed(named, "http://sso.corp.internal/as")
  assert targets.allowed(targets.server(localhost), "http://127.0.0.1:9/as")
}

fn host(url: String) -> Result(String, Nil) {
  case uri.parse(url) {
    Ok(uri.Uri(host: Some(host), ..)) -> Ok(host)
    _ -> Error(Nil)
  }
}

fn admitted(server: String, url: String, peer: albedo_http.Peer) -> Bool {
  targets.admission(targets.server(server), url)(peer) == Ok(Nil)
}
