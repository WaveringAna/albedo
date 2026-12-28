//// A paired app may call every daemon route that the web gateway's page can.
//// The one exception is under `/server/iroh`: there it reaches the pairing
//// management operations and never the companion's callbacks. A callback
//// reachable by a paired app would let it redeem invitations or report
//// connections as the companion. `http_iroh.paired_route` decides, and these
//// tests compare it with the two lists below over generated requests.

import albedo/http/http_iroh
import albedo_property
import gleam/http.{
  type Method, Connect, Delete, Get, Head, Options, Other, Patch, Post, Put,
  Trace,
}
import gleam/list
import qcheck

const methods = [
  Get,
  Post,
  Put,
  Patch,
  Delete,
  Head,
  Options,
  Connect,
  Trace,
  Other("PROPFIND"),
]

/// The pairing management shapes, below `/server/iroh`. `*` is one segment.
const management = [
  #(Post, ["invitations"]),
  #(Post, ["moves"]),
  #(Post, ["moves", "*"]),
  #(Get, ["browsers"]),
  #(Patch, ["browsers", "*"]),
  #(Delete, ["browsers", "*"]),
  #(Delete, []),
  #(Patch, []),
]

/// The companion's callbacks, below `/server/iroh`.
const callbacks = [
  #(Post, ["ready"]),
  #(Post, ["redeem"]),
  #(Get, ["browsers", "*"]),
  #(Post, ["browsers", "*", "connected"]),
  #(Post, ["delivered", "*"]),
]

fn matches(pattern: List(String), path: List(String)) -> Bool {
  case pattern, path {
    [], [] -> True
    ["*", ..pattern], [_, ..path] -> matches(pattern, path)
    [expected, ..pattern], [segment, ..path] ->
      expected == segment && matches(pattern, path)
    _, _ -> False
  }
}

fn listed(
  table: List(#(Method, List(String))),
  method: Method,
  rest: List(String),
) -> Bool {
  list.any(table, fn(entry) { entry.0 == method && matches(entry.1, rest) })
}

fn method() -> qcheck.Generator(Method) {
  let assert [first, ..rest] = methods
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn segment() -> qcheck.Generator(String) {
  let words = [
    "server", "iroh", "invitations", "browsers", "ready", "redeem", "connected",
    "delivered", "moves", "sessions", "settings",
  ]
  let assert [first, ..rest] = words
  qcheck.from_weighted_generators(
    #(2, qcheck.string()),
    list.map([first, ..rest], fn(word) { #(1, qcheck.return(word)) }),
  )
}

fn fill(pattern: List(String), filler: String) -> List(String) {
  list.map(pattern, fn(part) {
    case part {
      "*" -> filler
      part -> part
    }
  })
}

/// The part of a path below `/server/iroh`: a listed shape, or any segments.
fn below() -> qcheck.Generator(List(String)) {
  let shapes =
    list.map(list.append(management, callbacks), fn(entry) { entry.1 })
  let assert [first, ..rest] = shapes
  let shaped = {
    use pattern <- qcheck.bind(qcheck.from_generators(
      qcheck.return(first),
      list.map(rest, qcheck.return),
    ))
    qcheck.map(segment(), fill(pattern, _))
  }
  qcheck.from_weighted_generators(#(3, shaped), [
    #(2, qcheck.generic_list(segment(), qcheck.bounded_int(0, 5))),
  ])
}

pub fn under_server_iroh_only_management_is_reachable_test() -> Nil {
  albedo_property.run(3000, qcheck.tuple2(method(), below()), fn(request) {
    let #(method, rest) = request
    let allowed = http_iroh.paired_route(method, ["server", "iroh", ..rest])
    assert allowed == listed(management, method, rest)
    assert !{ allowed && listed(callbacks, method, rest) }
  })
}

pub fn every_other_route_is_reachable_test() -> Nil {
  albedo_property.run(
    2000,
    qcheck.tuple2(
      method(),
      qcheck.generic_list(segment(), qcheck.bounded_int(0, 8)),
    ),
    fn(request) {
      let #(method, path) = request
      let pairing = case path {
        ["server", "iroh", ..] -> True
        _ -> False
      }
      assert pairing || http_iroh.paired_route(method, path)
    },
  )
}
