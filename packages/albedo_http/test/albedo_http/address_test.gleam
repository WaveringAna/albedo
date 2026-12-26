//// Which zone an address is in: the first and last address of each range
//// in the IANA special-purpose registries against their neighbours, an
//// IPv4 address embedded in IPv6 judged as itself, every spelling the
//// resolver reads as one address, and a name's resolved addresses. A defect
//// here lets a public server's sign-in reach a private network, this
//// machine or a link-local address, or refuses a public one.

import albedo_http/address.{Loopback, Private, Public, Special}
import gleam/erlang/process
import gleam/list
import gleam/result

const zones = [
  #(Public, [
    "1.1.1.1", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0",
    "126.255.255.255", "128.0.0.0", "169.253.255.255", "169.255.0.0",
    "172.15.255.255", "172.32.0.0", "192.0.1.0", "192.0.3.0", "192.167.255.255",
    "192.169.0.0", "198.17.255.255", "198.20.0.0", "223.255.255.255", "2000::1",
    "2001:200::1", "2606:4700::1111", "2a00:1450::1", "3ffe:ffff::1",
    "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1",
  ]),
  #(Private, [
    "10.0.0.0", "10.255.255.255", "100.64.0.0", "100.101.102.103",
    "100.127.255.255", "172.16.0.0", "172.31.255.255", "192.168.0.0",
    "192.168.255.255", "fc00::", "fd7a:115c:a1e0::1", "fdff:ffff::1",
    "::ffff:10.0.0.1", "2002:c0a8:101::1",
  ]),
  #(Loopback, ["127.0.0.1", "127.255.255.255", "::1", "::ffff:127.0.0.1"]),
  #(Special, [
    "0.0.0.0", "0.255.255.255", "169.254.0.0", "169.254.169.254",
    "169.254.255.255", "192.0.0.0", "192.0.0.255", "192.0.2.0", "192.0.2.255",
    "192.88.99.1", "198.18.0.0", "198.19.255.255", "198.51.100.7", "203.0.113.7",
    "224.0.0.1", "239.255.255.255", "240.0.0.1", "255.255.255.255", "::",
    "fe80::1", "febf::1", "fec0::1", "ff02::1", "100::1", "2001::1",
    "2001:1ff::1", "2001:db8::1", "3fff::1", "::ffff:a9fe:a9fe",
    "64:ff9b::a9fe:a9fe", "4000::1", "fbff::1", "fe00::1",
  ]),
]

pub fn each_address_is_in_the_zone_the_registries_give_test() -> Nil {
  let misplaced = {
    use #(zone, hosts) <- list.flat_map(zones)
    use host <- list.filter_map(hosts)
    case address.parse(host) |> result.map(address.zone) == Ok(zone) {
      True -> Error(Nil)
      False -> Ok(host)
    }
  }
  assert misplaced == []
}

/// An attacker spells a loopback address any way the resolver accepts.
pub fn every_spelling_of_an_address_is_that_address_test() -> Nil {
  let loopback = address.parse("127.0.0.1")
  assert list.map(
      ["127.1", "0x7f.0.0.1", "0177.0.0.1", "2130706433", "127.000.000.001"],
      address.parse,
    )
    == list.repeat(loopback, 5)
  assert address.parse("::ffff:7f00:1") == address.parse("::ffff:127.0.0.1")
  assert address.parse("localhost") == Error(Nil)
  assert address.parse("mcp.example") == Error(Nil)
}

/// A literal resolves to itself, and a name to the addresses the resolver
/// answers.
pub fn a_name_resolves_to_its_addresses_test() -> Nil {
  let assert Ok(literal) = address.parse("10.0.0.30")
  assert address.resolve("10.0.0.30", 5000) == [literal]
  let local = address.resolve("localhost", 5000)
  assert local != []
  assert list.all(local, fn(found) { address.zone(found) == Loopback })
}

/// A family the resolver fails to answer for adds no address, and the
/// other's still count. Both families share one deadline, IPv4 asked first.
/// Defects: a slow or missing IPv6 answer taking a name's IPv4 addresses
/// with it, or each family waiting the whole timeout.
pub fn a_name_keeps_the_addresses_of_the_family_that_answered_test() -> Nil {
  let assert Ok(v4) = address.parse("10.0.0.30")
  let assert Ok(v6) = address.parse("fd7a:115c:a1e0::1")
  let answering = fn(inet, inet6) {
    fn(family, _) {
      case family {
        address.Inet -> inet
        address.Inet6 -> inet6
      }
    }
  }
  let resolve = fn(ask) { address.resolve_with("mcp.lan", 5000, ask) }
  assert resolve(answering(Ok([v4]), Error(Nil))) == [v4]
  assert resolve(answering(Error(Nil), Ok([v6]))) == [v6]
  assert resolve(answering(Ok([v4]), Ok([v6]))) == [v4, v6]
  assert resolve(answering(Error(Nil), Error(Nil))) == []
  let asked = process.new_subject()
  let slow = fn(family, left) {
    process.send(asked, #(family, left))
    // nolint: albedo_test_sleep -- Simulated slow DNS family lookup to test remaining deadline budget.
    process.sleep(60)
    Ok([v4])
  }
  // IPv6 gets only what IPv4 left of the deadline, which is long enough that a
  // busy machine does not use it up.
  assert address.resolve_with("mcp.lan", 5000, slow) == [v4, v4]
  let assert Ok(#(address.Inet, first)) = process.receive(asked, 0)
  let assert Ok(#(address.Inet6, second)) = process.receive(asked, 0)
  assert first <= 5000 && second <= 4940
  // A deadline IPv4 used up leaves IPv6 unasked.
  assert address.resolve_with("mcp.lan", 30, slow) == [v4]
  let assert Ok(#(address.Inet, _)) = process.receive(asked, 0)
  assert process.receive(asked, 0) == Error(Nil)
}
