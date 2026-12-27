//// Which route an outbound call takes (robot-docs/network.md): a model
//// request takes its profile's proxy, else its service's route, else the
//// default, else goes direct; `direct` anywhere in that order wins over what
//// follows. A defect sends a call through the wrong proxy or around a
//// refusing one. The policy is pure over a saved `network` section, so the
//// whole space of small sections runs here rather than one daemon per case.

import albedo_http/route.{type Route, Direct, Proxy, Socks5, Socks5h}
import albedo_property
import albedo_sdk/network
import albedo_sdk/settings
import gleam/dynamic
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

/// A saved section, as entries, and the call to route.
type Case {
  Case(
    services: List(#(String, String)),
    profiles: List(#(String, String)),
    profile: Option(String),
    service: String,
  )
}

const proxies = [
  #("tor", "socks5h://127.0.0.1:9050"),
  #("corp", "socks5://10.0.0.1:1080"),
]

pub fn the_first_route_set_in_precedence_order_wins_test() -> Nil {
  use case_ <- albedo_property.run(400, case_())
  let assert Ok(saved) =
    settings.parse(
      network.section(),
      dynamic.properties([
        #(dynamic.string("proxies"), entries(proxies)),
        #(dynamic.string("services"), entries(case_.services)),
        #(dynamic.string("profiles"), entries(case_.profiles)),
      ]),
    )
  let service = case case_.service {
    "models" -> network.Models
    id -> network.Extension(id)
  }
  assert network.route(saved, case_.profile, service) == Ok(expected(case_))
}

/// Worked from the precedence rule, one level at a time.
fn expected(case_: Case) -> Route {
  let profile = case case_.profile {
    Some(name) -> list.key_find(case_.profiles, name)
    None -> Error(Nil)
  }
  let chosen = case profile {
    Ok(name) -> name
    Error(Nil) ->
      case list.key_find(case_.services, case_.service) {
        Ok(name) -> name
        Error(Nil) ->
          case list.key_find(case_.services, "default") {
            Ok(name) -> name
            Error(Nil) -> "direct"
          }
      }
  }
  case chosen {
    "tor" -> Proxy(Socks5h, "127.0.0.1", 9050)
    "corp" -> Proxy(Socks5, "10.0.0.1", 1080)
    _ -> Direct
  }
}

fn case_() -> Generator(Case) {
  let choice = one_of(["direct", "tor", "corp"])
  let entries = fn(keys) {
    qcheck.generic_list(
      qcheck.tuple2(one_of(keys), choice),
      qcheck.bounded_int(0, 3),
    )
    |> qcheck.map(fn(entries) {
      list.unique(list.map(entries, fn(e) { e.0 }))
      |> list.filter_map(fn(key) {
        list.key_find(entries, key) |> result_pair(key)
      })
    })
  }
  use services <- qcheck.bind(entries(["default", "openai", "models"]))
  use profiles <- qcheck.bind(entries(["work", "home"]))
  use profile <- qcheck.bind(
    qcheck.option_from(one_of(["work", "home", "other"])),
  )
  use service <- qcheck.map(one_of(["openai", "models", "claude"]))
  Case(services:, profiles:, profile:, service:)
}

fn result_pair(
  found: Result(String, Nil),
  key: String,
) -> Result(#(String, String), Nil) {
  case found {
    Ok(value) -> Ok(#(key, value))
    Error(Nil) -> Error(Nil)
  }
}

fn entries(pairs: List(#(String, String))) -> dynamic.Dynamic {
  dynamic.properties(
    list.map(pairs, fn(pair) {
      #(dynamic.string(pair.0), dynamic.string(pair.1))
    }),
  )
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
