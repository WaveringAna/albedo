//// Extension selection over generated registries, defaults, global choices
//// and session overrides (robot-docs/extensions.md "Selection"). The
//// defects: registry order lost, an override or default ignored, two
//// compaction strategies kept beside an explicit choice, a saved `python`
//// choice (an extension in earlier releases) changing the selection or
//// refused, a global default change that leaves an invalid selection, two
//// strategies enabled at once accepted, and an uninstalled name enabled.
//// Selection is pure over its inputs, so no store or daemon is needed.

import albedo/assembly/composition/selection
import albedo_property
import albedo_rolling as rolling
import albedo_sdk/extension
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import qcheck.{type Generator}

/// Names a generated registry draws from: two compaction strategies and
/// three plain extensions.
const strategies = ["lcm", "rolling"]

const plain = ["alpha", "beta", "gamma"]

/// Names that are never installed: the legacy harness base and a stranger.
const absent = ["python", "ghost"]

type Spec {
  Spec(name: String, requires: List(String))
}

fn compaction(name: String) -> Bool {
  list.contains(strategies, name)
}

fn build(spec: Spec) -> extension.Extension {
  let plugins = case compaction(spec.name) {
    True -> [
      extension.CompactionPlugin(
        rolling.strategy(fn() { Ok(rolling.Config(Some(10_000), 90, 25)) }),
      ),
    ]
    False -> []
  }
  extension.Extension(
    spec.name,
    "",
    spec.requires,
    plugins,
    fn(_) { Ok(Nil) },
    tables: [],
    uses: [],
  )
}

fn subset(names: List(String)) -> Generator(List(String)) {
  use keep <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.bool(),
    list.length(names),
  ))
  list.zip(names, keep)
  |> list.filter(fn(pair) { pair.1 })
  |> list.map(fn(pair) { pair.0 })
}

/// An installed registry in a generated order. A plain extension may
/// require any other name, installed or not.
fn registry() -> Generator(List(Spec)) {
  use names <- qcheck.bind(subset(list.append(strategies, plain)))
  use order <- qcheck.bind(qcheck.fixed_length_list_from(
    qcheck.bounded_int(0, 100),
    list.length(names),
  ))
  let names =
    list.zip(order, names)
    |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    |> list.map(fn(pair) { pair.1 })
  use requires <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.from_weighted_generators(#(4, qcheck.return([])), [
      #(1, qcheck.map(choice_name(), fn(name) { [name] })),
    ]),
    list.length(names),
  ))
  list.zip(names, requires)
  |> list.map(fn(pair) {
    case compaction(pair.0) {
      True -> Spec(pair.0, [])
      False -> Spec(pair.0, list.filter(pair.1, fn(name) { name != pair.0 }))
    }
  })
}

fn choice_name() -> Generator(String) {
  let names = list.flatten([strategies, plain, absent])
  qcheck.from_generators(
    qcheck.return("python"),
    list.map(names, qcheck.return),
  )
}

/// Choices with unique names, each true or false.
fn choices() -> Generator(List(#(String, Bool))) {
  use names <- qcheck.bind(subset(list.flatten([strategies, plain, absent])))
  use values <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.bool(),
    list.length(names),
  ))
  list.zip(names, values)
}

type Case {
  Case(
    registry: List(Spec),
    built_in: List(String),
    global: List(#(String, Bool)),
    overrides: List(#(String, Bool)),
  )
}

fn cases() -> Generator(Case) {
  use registry <- qcheck.bind(registry())
  use built_in <- qcheck.bind(subset(list.append(strategies, plain)))
  use global <- qcheck.bind(choices())
  use overrides <- qcheck.map(choices())
  Case(registry, built_in, global, overrides)
}

fn names(extensions: List(extension.Extension)) -> List(String) {
  list.map(extensions, fn(item) { item.name })
}

/// Whether `found` keeps the relative order of `registry`.
fn in_order(found: List(String), registry: List(String)) -> Bool {
  case found, registry {
    [], _ -> True
    _, [] -> False
    [a, ..rest], [b, ..others] if a == b -> in_order(rest, others)
    _, [_, ..others] -> in_order(found, others)
  }
}

pub fn a_session_runs_its_overrides_over_the_defaults_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use case_ <- albedo_property.run(500, cases())
  let installed = list.map(case_.registry, build)
  let registry = names(installed)
  let defaults = case_.built_in
  let selected = names(selection.select(installed, defaults, case_.overrides))
  assert in_order(selected, registry)
  let wanted = fn(name) {
    case list.key_find(case_.overrides, name) {
      Ok(value) -> value
      Error(Nil) -> list.contains(defaults, name)
    }
  }
  // Every plain extension follows its override, else the defaults.
  list.each(registry, fn(name) {
    case compaction(name) {
      True -> Nil
      False -> {
        assert list.contains(selected, name) == wanted(name)
      }
    }
  })
  check_strategies(registry, selected, wanted, case_.overrides)
  // A saved choice for `python`, or for a name nothing installs, changes
  // nothing.
  let without =
    list.filter(case_.overrides, fn(pair) { !list.contains(absent, pair.0) })
  assert names(selection.select(installed, defaults, without)) == selected
}

fn check_strategies(
  registry: List(String),
  selected: List(String),
  wanted: fn(String) -> Bool,
  overrides: List(#(String, Bool)),
) -> Nil {
  // A strategy runs only if wanted. When one wanted strategy is chosen
  // explicitly, the strategies only the defaults enable give way to it.
  let wanted_strategies =
    list.filter(registry, fn(name) { compaction(name) && wanted(name) })
  let chosen =
    list.filter(wanted_strategies, fn(name) {
      list.key_find(overrides, name) == Ok(True)
    })
  let running = list.filter(selected, compaction)
  case list.length(wanted_strategies) > 1, chosen {
    True, [_, ..] -> {
      assert running == chosen
    }
    _, _ -> {
      assert running == wanted_strategies
    }
  }
}

pub fn global_choices_replace_built_in_defaults_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use case_ <- albedo_property.run(500, cases())
  let installed = list.map(case_.registry, build)
  let global = dict.from_list(case_.global)
  let defaults =
    selection.defaults_with(installed, case_.built_in, global) |> set.from_list
  // A built-in default stays unless the user turned it off; a name the user
  // turned on is added.
  let wanted = fn(name) {
    case dict.get(global, name) {
      Ok(value) -> value
      Error(Nil) -> list.contains(case_.built_in, name)
    }
  }
  let candidates =
    list.flatten([strategies, plain, absent])
    |> list.filter(wanted)
  let installed_strategies = names(installed) |> list.filter(compaction)
  let wanted_strategies =
    list.filter(candidates, list.contains(installed_strategies, _))
  let chosen =
    list.filter(wanted_strategies, fn(name) {
      dict.get(global, name) == Ok(True)
    })
  let expected = case list.length(wanted_strategies) > 1, chosen {
    True, [_, ..] ->
      list.filter(candidates, fn(name) {
        !list.contains(wanted_strategies, name) || list.contains(chosen, name)
      })
    _, _ -> candidates
  }
  assert defaults == set.from_list(expected)
}

type Change {
  Change(name: String, value: Option(Bool))
}

fn changes() -> Generator(List(Change)) {
  use names <- qcheck.bind(subset(list.flatten([strategies, plain, absent])))
  use values <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(True)),
      qcheck.return(Some(False)),
    ]),
    list.length(names),
  ))
  list.zip(names, values) |> list.map(fn(pair) { Change(pair.0, pair.1) })
}

pub fn a_global_default_change_is_recorded_only_when_valid_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use #(case_, changes) <- albedo_property.run(
    800,
    qcheck.tuple2(cases(), changes()),
  )
  let installed = list.map(case_.registry, build)
  let registry = names(installed)
  let installed_name = fn(name) { list.contains(registry, name) }
  let enabled_strategies =
    list.filter(changes, fn(change) {
      change.value == Some(True)
      && compaction(change.name)
      && installed_name(change.name)
    })
  let stranger =
    list.any(changes, fn(change) {
      change.value == Some(True)
      && change.name != "python"
      && !installed_name(change.name)
    })
  let answer =
    selection.change_defaults(
      installed,
      case_.built_in,
      case_.global,
      list.map(changes, fn(change) { #(change.name, change.value) }),
    )
  let expected =
    expected_defaults(case_, changes, enabled_strategies, installed_name)
  let valid =
    selection.validate_selection(selection.select(
      installed,
      case_.built_in,
      expected,
    ))
    == Ok(Nil)
  case list.length(enabled_strategies) > 1, stranger, valid, answer {
    True, _, _, _ -> {
      assert answer == Error(selection.ConflictingStrategies)
    }
    False, True, _, Error(selection.InvalidSelection(_)) -> Nil
    False, True, _, _ -> panic as "enabled an extension that is not installed"
    False, False, False, Error(selection.InvalidSelection(_)) -> Nil
    False, False, True, Ok(saved) -> {
      assert dict.from_list(saved) == dict.from_list(expected)
    }
    False, False, _, _ ->
      panic as "saved an invalid default or refused a valid one"
  }
}

fn expected_defaults(
  case_: Case,
  changes: List(Change),
  enabled_strategies: List(Change),
  installed_name: fn(String) -> Bool,
) -> List(#(String, Bool)) {
  // What the contract says is saved: each change as asked (a value sets
  // the name, none removes it), and when exactly one strategy is newly
  // enabled, the other strategies' earlier choices to run are cleared.

  applied(case_.global, changes)
  |> list.filter(fn(pair) {
    case enabled_strategies {
      [Change(chosen, _)] ->
        !{
          pair.1
          && pair.0 != chosen
          && compaction(pair.0)
          && installed_name(pair.0)
          && !list.any(changes, fn(change) { change.name == pair.0 })
        }
      _ -> True
    }
  })
}

fn applied(
  current: List(#(String, Bool)),
  changes: List(Change),
) -> List(#(String, Bool)) {
  list.fold(changes, dict.from_list(current), fn(saved, change) {
    case change.value {
      Some(value) -> dict.insert(saved, change.name, value)
      None -> dict.delete(saved, change.name)
    }
  })
  |> dict.to_list
}
