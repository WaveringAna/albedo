//// Where an MCP server's sign-in may send the daemon. The server names most
//// of what a sign-in asks: the resource metadata its 401 points at, its
//// authorization servers and their endpoints. A URL it names may not reach
//// into a more private zone than the server's own (2026-07-28 security
//// best practices, "Server-Side Request Forgery (SSRF)"): a public server
//// may name only public addresses; one on a private network (RFC 1918, a
//// tailnet's 100.64.0.0/10, IPv6 unique local) may name private ones too;
//// only one on this machine may name loopback; and link-local addresses,
//// cloud metadata among them, or another special-purpose range only on the
//// server's own host.
////
//// The server's host is resolved once, when its sign-in or refresh starts,
//// and its zone is the widest of the addresses answered: a family the
//// resolver fails to answer for adds none, and a host with none is public.
//// Through
//// a proxy that resolves names itself (HTTP CONNECT or socks5h) nothing is
//// resolved here, so the host's name does not leak to the local resolver: a
//// literal host is in its own zone, `localhost` on this machine, and any
//// other name public.
////
//// A named URL's literal host is checked when discovery accepts it. Every
//// request is checked again before it connects and on its connected socket
//// before its first byte: on a direct or socks5 route against the address
//// it reaches, so a name that resolves into a more private zone, at the
//// first lookup or a later one (DNS rebinding), is refused too; through a
//// resolving proxy against the literal host alone. A request to the
//// server's own host may reach an address its zone may name, or one that
//// host resolved to when the sign-in started when every address it resolved
//// to is in that address's zone: a host on link-local alone still reaches
//// itself, while one that resolves into several zones reaches only what the
//// widest may name, so the server can neither rebind its own name into a
//// more private zone nor publish a more private address beside its own. Not
//// stopped: the server naming its own host on another port, and through a
//// resolving proxy, a name the proxy resolves into a private zone.

import albedo_http.{type Peer, Proxied, Reached}
import albedo_http/address.{type Address, type Zone, Loopback, Private, Public}
import albedo_http/route
import albedo_sdk/network_context
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/uri

pub const refusal =
  "the server named an address more private than its own, which albedo does not reach for it"

/// How long resolving the server's own host may take.
const resolve_ms = 5000

/// An MCP server as its sign-in's targets are judged: its URL, its host,
/// the addresses that host resolved to when the sign-in started, and the
/// zone they put it in.
pub opaque type Server {
  Server(url: String, host: String, addresses: List(Address), zone: Zone)
}

/// The server at `url`, its host resolved now under the process's route.
pub fn server(url: String) -> Server {
  let host = host(url) |> result.unwrap("")
  let addresses = case network_context.current() {
    route.Proxy(route.HttpConnect, ..) | route.Proxy(route.Socks5h, ..) ->
      address.parse(host) |> result.map(list.wrap) |> result.unwrap([])
    route.Direct | route.Proxy(route.Socks5, ..) ->
      address.resolve(host, resolve_ms)
  }
  resolved(url, addresses)
}

/// The server at `url` whose host resolved to `addresses`.
@internal
pub fn resolved(url: String, addresses: List(Address)) -> Server {
  let host = host(url) |> result.unwrap("")
  Server(url, host, addresses, zone_of(host, addresses))
}

pub fn url(server: Server) -> String {
  server.url
}

/// Whether the sign-in of `server` may name `url`: one on the server's own
/// host, or one whose host is a name or an address in a zone the server may
/// name.
pub fn allowed(server: Server, url: String) -> Bool {
  case host(url) {
    Ok(named) -> same(server.host, named) || nameable(server.zone, named)
    Error(Nil) -> False
  }
}

/// The admission check for a request of `server`'s sign-in to `url`, run
/// before the request connects and again on its socket.
pub fn admission(
  server: Server,
  url: String,
) -> fn(Peer) -> Result(Nil, String) {
  let reachable = case host(url) {
    Ok(named) -> reachable_from(server, named)
    Error(Nil) -> fn(_) { False }
  }
  fn(peer) {
    use <- bool.guard(when: !reachable(peer), return: Error(refusal))
    Ok(Nil)
  }
}

/// Which peers a request of `server`'s sign-in to `named` may reach.
fn reachable_from(server: Server, named: String) -> fn(Peer) -> Bool {
  let own = same(server.host, named)
  fn(peer) {
    case peer, own {
      Reached(reached), True ->
        may_name(server.zone, address.zone(reached))
        || {
          list.contains(server.addresses, reached)
          && list.all(server.addresses, fn(resolved) {
            address.zone(resolved) == address.zone(reached)
          })
        }
      Reached(reached), False -> may_name(server.zone, address.zone(reached))
      Proxied, True -> True
      Proxied, False -> nameable(server.zone, named)
    }
  }
}

/// Whether a server reaching `reach` may name `zone`.
fn may_name(reach: Zone, zone: Zone) -> Bool {
  case zone, reach {
    Public, _ -> True
    Private, Private | Private, Loopback -> True
    Loopback, Loopback -> True
    _, _ -> False
  }
}

/// Whether a server reaching `reach` may name `host`: a name is decided by
/// the address a request reaches.
fn nameable(reach: Zone, host: String) -> Bool {
  case local_name(host), address.parse(host) {
    True, _ -> may_name(reach, Loopback)
    False, Ok(literal) -> may_name(reach, address.zone(literal))
    False, Error(Nil) -> True
  }
}

/// The widest zone of `addresses`, which `host` resolved to: loopback only
/// when all are on this machine, private only when all are on this machine
/// or a private network, else public, as it is when there are none.
fn zone_of(host: String, addresses: List(Address)) -> Zone {
  use <- bool.guard(when: local_name(host), return: Loopback)
  let zones = list.map(addresses, address.zone)
  let within = fn(allowed) {
    zones != [] && list.all(zones, list.contains(allowed, _))
  }
  use <- bool.guard(when: within([Loopback]), return: Loopback)
  use <- bool.guard(when: within([Loopback, Private]), return: Private)
  Public
}

/// A URL's host in lowercase, without the trailing dots that name the same
/// host (`localhost.` is `localhost`).
fn host(url: String) -> Result(String, Nil) {
  case uri.parse(url) {
    Ok(uri.Uri(host: Some(host), ..)) -> Ok(canonical_host(host))
    _ -> Error(Nil)
  }
}

/// `host` in lowercase, without trailing dots.
pub fn canonical_host(host: String) -> String {
  let host = string.lowercase(host)
  let size = string.code_unit_size(host)
  case string.ends_with(host, ".") {
    True ->
      bit_array.slice(bit_array.from_string(host), 0, size - 1)
      |> result.try(bit_array.to_string)
      |> result.map(canonical_host)
      |> result.unwrap(host)
    False -> host
  }
}

/// One host: the same name, or two spellings of this machine's loopback.
fn same(home: String, named: String) -> Bool {
  home == named || loopback_host(home) && loopback_host(named)
}

fn loopback_host(host: String) -> Bool {
  local_name(host)
  || address.parse(host) |> result.map(address.zone) == Ok(Loopback)
}

/// `localhost` and the names under it, which always name this machine
/// (RFC 6761 section 6.3), with or without a trailing dot.
fn local_name(host: String) -> Bool {
  let host = canonical_host(host)
  host == "localhost" || string.ends_with(host, ".localhost")
}
