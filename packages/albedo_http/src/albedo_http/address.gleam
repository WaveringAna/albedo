//// IP addresses as a connection sees them: a literal host read the way the
//// resolver reads it, what a name resolves to, the address a socket is
//// connected to, and the zone an address is in: public, a private network,
//// this machine, or another special-purpose range such as link-local (RFC
//// 6890 and the IANA IPv4 and IPv6 special-purpose address registries).

import albedo_clock
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/result

/// An IPv4 or IPv6 address as one unsigned integer.
pub opaque type Address {
  V4(value: Int)
  V6(value: Int)
}

/// The address a literal host names, in any spelling the resolver accepts
/// (`127.1`, `0x7f.0.0.1` and `2130706433` all name 127.0.0.1), or Error
/// for a name.
pub fn parse(host: String) -> Result(Address, Nil) {
  parse_address(charlist.from_string(host))
  |> result.replace_error(Nil)
  |> result.try(from_tuple)
}

/// An `inet` address tuple: four bytes or eight 16-bit groups.
@internal
pub fn from_tuple(tuple: Dynamic) -> Result(Address, Nil) {
  case tuple_size(tuple) {
    4 -> joined(tuple, 0, 4, 8, 0) |> result.map(V4)
    8 -> joined(tuple, 0, 8, 16, 0) |> result.map(V6)
    _ -> Error(Nil)
  }
}

/// The `inet` tuple of `address`, the form gen_tcp dials.
@internal
pub fn to_tuple(address: Address) -> Dynamic {
  case address {
    V4(value) -> split(value, 4, 8)
    V6(value) -> split(value, 8, 16)
  }
}

/// `address` as `inet` writes it, which `parse` reads back.
@internal
pub fn to_string(address: Address) -> String {
  charlist.to_string(ntoa(to_tuple(address)))
}

/// `value` as a tuple of `count` parts, each `bits` wide, most significant
/// first.
fn split(value: Int, count: Int, bits: Int) -> Dynamic {
  list_to_tuple(parts(value, count, bits, []))
}

/// The low `count` parts of `value`, each `bits` wide, before `after`.
fn parts(value: Int, count: Int, bits: Int, after: List(Int)) -> List(Int) {
  use <- bool.guard(when: count == 0, return: after)
  let part = int.bitwise_and(value, power(bits) - 1)
  parts(int.bitwise_shift_right(value, bits), count - 1, bits, [part, ..after])
}

/// The parts of `tuple` from `index` on, each `bits` wide, after `value`.
fn joined(
  tuple: Dynamic,
  index: Int,
  count: Int,
  bits: Int,
  value: Int,
) -> Result(Int, Nil) {
  use <- bool.guard(when: index == count, return: Ok(value))
  use part <- result.try(
    decode.run(tuple, decode.at([index], decode.int))
    |> result.replace_error(Nil),
  )
  let value = int.bitwise_or(int.bitwise_shift_left(value, bits), part)
  joined(tuple, index + 1, count, bits, value)
}

/// How far an address reaches, from the widest.
pub type Zone {
  /// Globally reachable.
  Public
  /// A private network: RFC 1918, the shared address space (100.64.0.0/10,
  /// where tailnets live) or IPv6 unique local addresses (fc00::/7).
  Private
  /// This machine: 127.0.0.0/8 or ::1.
  Loopback
  /// Any other special-purpose range: unspecified, link-local (where cloud
  /// metadata services answer), documentation, benchmarking, multicast or
  /// reserved.
  Special
}

/// The zone `address` is in. An IPv4 address mapped into IPv6, behind the
/// well-known NAT64 prefix or inside a 6to4 prefix is in its IPv4 zone.
pub fn zone(address: Address) -> Zone {
  case address {
    V4(value) -> v4_zone(value)
    V6(value) ->
      case embedded(value) {
        Ok(v4) -> v4_zone(v4)
        Error(Nil) -> v6_zone(value)
      }
  }
}

fn v4_zone(value: Int) -> Zone {
  let any = fn(ranges) { list.any(ranges, in(value, 32, _)) }
  use <- bool.guard(when: any(v4_private), return: Private)
  use <- bool.guard(when: in(value, 32, #(0x7f000000, 8)), return: Loopback)
  use <- bool.guard(when: any(v4_special), return: Special)
  Public
}

fn v6_zone(value: Int) -> Zone {
  use <- bool.guard(when: value == 1, return: Loopback)
  use <- bool.guard(
    when: in(value, 128, #(0xfc * power(120), 7)),
    return: Private,
  )
  use <- bool.guard(
    when: !in(value, 128, #(0x2000 * power(112), 3))
      || list.any(v6_special, in(value, 128, _)),
    return: Special,
  )
  Public
}

/// The addresses `host` names: itself when it is a literal, else those the
/// resolver answers for it, IPv4 then IPv6, both within one `timeout_ms`. A
/// family the resolver fails to answer for, such as by timing out or by
/// having no IPv6 here, contributes none, so a host has no address only when
/// neither family was answered with one.
pub fn resolve(host: String, timeout_ms: Int) -> List(Address) {
  resolve_with(host, timeout_ms, fn(family, timeout) {
    getaddrs(charlist.from_string(host), family, timeout)
    |> result.map(list.filter_map(_, from_tuple))
    |> result.replace_error(Nil)
  })
}

/// `resolve` with `ask` answering for a family within the milliseconds left.
@internal
pub fn resolve_with(
  host: String,
  timeout_ms: Int,
  ask: fn(Family, Int) -> Result(List(Address), Nil),
) -> List(Address) {
  resolve_with_clock(host, timeout_ms, albedo_clock.monotonic_ms, ask)
}

@internal
pub fn resolve_with_clock(
  host: String,
  timeout_ms: Int,
  now_ms: fn() -> Int,
  ask: fn(Family, Int) -> Result(List(Address), Nil),
) -> List(Address) {
  case parse(host) {
    Ok(address) -> [address]
    Error(Nil) -> {
      let deadline = now_ms() + timeout_ms
      use family <- list.flat_map([Inet, Inet6])
      let left = deadline - now_ms()
      use <- bool.guard(when: left <= 0, return: [])
      ask(family, left) |> result.unwrap([])
    }
  }
}

/// An address family the resolver answers for.
@internal
pub type Family {
  Inet
  Inet6
}

/// The IPv4 address in an IPv4-mapped (::ffff:0:0/96), NAT64
/// (64:ff9b::/96) or 6to4 (2002::/16) address.
fn embedded(value: Int) -> Result(Int, Nil) {
  let low = int.bitwise_and(value, 0xffffffff)
  case
    in(value, 128, #(0xffff * power(32), 96)),
    in(value, 128, #(0x64ff9b * power(96), 96)),
    in(value, 128, #(0x2002 * power(112), 16))
  {
    True, _, _ | _, True, _ -> Ok(low)
    _, _, True ->
      Ok(int.bitwise_and(int.bitwise_shift_right(value, 80), 0xffffffff))
    False, False, False -> Error(Nil)
  }
}

/// IPv4 private networks, as `#(base, prefix length)`: 10.0.0.0/8,
/// 100.64.0.0/10, 172.16.0.0/12 and 192.168.0.0/16.
const v4_private = [
  #(0x0a000000, 8),
  #(0x64400000, 10),
  #(0xac100000, 12),
  #(0xc0a80000, 16),
]

/// The other IPv4 ranges that are not globally reachable, loopback aside.
const v4_special = [
  #(0x00000000, 8),
  #(0xa9fe0000, 16),
  #(0xc0000000, 24),
  #(0xc0000200, 24),
  #(0xc0586300, 24),
  #(0xc6120000, 15),
  #(0xc6336400, 24),
  #(0xcb007100, 24),
  #(0xe0000000, 3),
]

/// Ranges inside 2000::/3, the global unicast block, that are not globally
/// reachable: IETF protocol assignments (2001::/23) and documentation
/// (2001:db8::/32, 3fff::/20).
const v6_special = [
  #(0x20010000000000000000000000000000, 23),
  #(0x20010db8000000000000000000000000, 32),
  #(0x3fff0000000000000000000000000000, 20),
]

fn in(value: Int, bits: Int, range: #(Int, Int)) -> Bool {
  let #(base, length) = range
  int.bitwise_shift_right(value, bits - length)
  == int.bitwise_shift_right(base, bits - length)
}

fn power(bits: Int) -> Int {
  int.bitwise_shift_left(1, bits)
}

@external(erlang, "inet", "parse_address")
fn parse_address(host: Charlist) -> Result(Dynamic, Dynamic)

@external(erlang, "inet", "getaddrs")
fn getaddrs(
  host: Charlist,
  family: Family,
  timeout: Int,
) -> Result(List(Dynamic), Dynamic)

@external(erlang, "inet", "ntoa")
fn ntoa(tuple: Dynamic) -> Charlist

@external(erlang, "erlang", "list_to_tuple")
fn list_to_tuple(parts: List(Int)) -> Dynamic

@external(erlang, "erlang", "tuple_size")
fn tuple_size(tuple: Dynamic) -> Int
