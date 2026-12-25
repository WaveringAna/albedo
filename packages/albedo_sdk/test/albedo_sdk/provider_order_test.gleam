//// The user's provider order under generated histories of moves and switches,
//// with providers installed and removed in between. The defects: a provider listed twice or lost, a move that
//// is not one adjacent swap, a switch that flips another provider, a
//// provider turned off still tried, and a provider not installed now losing
//// its saved place or its off switch.

import albedo_property
import albedo_sdk/provider_order.{
  type Change, type Ranked, Down, Preference, Toggle, Up,
} as order
import albedo_sdk/settings
import gleam/list
import gleam/set
import gleam/string
import qcheck.{type Generator}

const names = ["exa", "perplexity", "codex", "claude", "antigravity"]

type Op {
  Change(name: String, change: Change)
  /// Only these providers are installed from now on.
  Install(names: List(String))
}

pub fn the_order_keeps_each_provider_once_and_moves_only_what_was_asked_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(saved, ops) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.tuple2(
        qcheck.generic_list(name(), qcheck.bounded_int(0, 6)),
        qcheck.generic_list(name(), qcheck.bounded_int(0, 3)),
      ),
      qcheck.generic_list(op(), qcheck.bounded_int(1, 20)),
    ),
  )
  let start = #(Preference(saved.0, saved.1), names)
  let _ =
    list.fold(ops, start, fn(state, op) {
      let #(preference, installed) = state
      case op {
        Install(chosen) -> #(preference, list.unique(chosen))
        Change(target, change) -> {
          let providers = providers(installed)
          let before = order.ranked(saved_order(), providers, preference)
          let next =
            order.changed(saved_order(), preference, providers, target, change)
          let after = order.ranked(saved_order(), providers, next)
          check(before, after, target, change, installed)
          // A provider not installed keeps its saved place and switch.
          let hidden = fn(p: order.Preference) {
            #(
              list.filter(list.unique(p.order), fn(n) {
                !list.contains(installed, n)
              }),
              set.from_list(
                list.filter(p.off, fn(n) { !list.contains(installed, n) }),
              ),
            )
          }
          assert hidden(next) == hidden(preference)
            as "a provider not installed lost its place or its switch"
          #(next, installed)
        }
      }
    })
  Nil
}

fn check(
  before: List(Ranked(String)),
  after: List(Ranked(String)),
  target: String,
  change: Change,
  installed: List(String),
) -> Nil {
  assert list.sort(listed(after), string.compare)
    == list.sort(list.unique(installed), string.compare)
    as "a provider is listed twice or lost"
  assert listed(list.filter(after, fn(entry) { entry.on }))
    == order.tried(after)
    as "the order tried is not the order listed, without the ones turned off"
  let before_names = listed(before)
  case list.contains(before_names, target), change {
    False, _ -> {
      assert after == before as "a provider not installed moved others"
    }
    True, Toggle -> {
      assert listed(after) == before_names
      assert set.from_list(on(after))
        == case list.contains(on(before), target) {
          True -> set.delete(set.from_list(on(before)), target)
          False -> set.insert(set.from_list(on(before)), target)
        }
    }
    True, Up -> {
      assert listed(after) == swapped(before_names, target, -1)
    }
    True, Down -> {
      assert listed(after) == swapped(before_names, target, 0)
    }
  }
}

fn listed(ranked: List(Ranked(String))) -> List(String) {
  list.map(ranked, fn(entry) { entry.provider })
}

fn on(ranked: List(Ranked(String))) -> List(String) {
  list.filter(ranked, fn(entry) { entry.on }) |> listed
}

/// `names` with `target` traded with its neighbour above (-1) or below (0);
/// unchanged at either end.
fn swapped(names: List(String), target: String, offset: Int) -> List(String) {
  let index = list.take_while(names, fn(n) { n != target }) |> list.length
  let at = index + offset
  case at >= 0 && at + 1 < list.length(names) {
    False -> names
    True -> {
      let #(before, rest) = list.split(names, at)
      let assert [first, second, ..after] = rest
      list.flatten([before, [second, first], after])
    }
  }
}

fn saved_order() -> order.Order(String) {
  order.Order("test", "test", settings.Tools, fn(name) { name })
}

/// The installed providers, in registry order.
fn providers(installed: List(String)) -> List(String) {
  list.filter(names, list.contains(installed, _))
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map2(
        name(),
        qcheck.from_generators(qcheck.return(Up), [
          qcheck.return(Down),
          qcheck.return(Toggle),
        ]),
        Change,
      ),
    ),
    [
      #(
        1,
        qcheck.map(
          qcheck.generic_list(name(), qcheck.bounded_int(1, 5)),
          Install,
        ),
      ),
    ],
  )
}

fn name() -> Generator(String) {
  let assert [first, ..rest] = names
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
