//// Which settings a conversation is asked to change, against what its agent
//// reports. The property is the contract: setting what `changes` names
//// leaves nothing to change, and nothing it names was already so.

import albedo/agent/acp_client/options.{Wanted}
import albedo/agent/acp_client/wire.{Choice, ConfigOption}
import albedo_property
import gleam/list
import gleam/option.{None, Some}
import qcheck

const live = [
  ConfigOption(
    "model",
    "Model",
    "model",
    "a",
    [
      Choice("a", "A"),
      Choice("b", "B"),
    ],
  ),
  ConfigOption(
    "thought_level",
    "Thinking",
    "",
    "low",
    [
      Choice("low", "Low"),
      Choice("high", "High"),
    ],
  ),
  ConfigOption("mode", "Mode", "", "default", []),
]

pub fn only_what_differs_is_set_test() -> Nil {
  assert options.changes(
      live,
      options.wanted("a", Some("low"), Some("default")),
    )
    == []
  assert options.changes(live, options.wanted("b", Some("high"), Some("plan")))
    == [#("model", "b"), #("thought_level", "high"), #("mode", "plan")]
  assert options.changes(live, options.wanted("a", None, None)) == []
}

/// A thought level the agent does not list is skipped; a model it does not
/// list is still asked for, so the agent's refusal reaches the person.
pub fn a_level_the_agent_does_not_offer_is_not_asked_for_test() -> Nil {
  assert options.changes(live, options.wanted("zzz", Some("xhigh"), None))
    == [#("model", "zzz")]
}

/// Agents do not agree on what the thought level is called: `omp` gives it
/// the id `thinking` in the category `thought_level`, Mistral Vibe the id
/// and category `thinking`. It is set under the agent's id, and `none` is
/// the agent's `off`.
pub fn the_thought_level_is_set_under_the_agent_s_name_for_it_test() -> Nil {
  let levels = fn(category, values) {
    [
      ConfigOption("model", "Model", "model", "a", [Choice("a", "A")]),
      ConfigOption(
        "thinking",
        "Thinking",
        category,
        "auto",
        list.map(values, Choice(_, "")),
      ),
    ]
  }
  let omp = levels("thought_level", ["off", "auto", "low", "high", "max"])
  let by_id = levels("thinking", ["off", "high"])
  assert options.changes(omp, options.wanted("a", Some("high"), None))
    == [#("thinking", "high")]
  assert options.changes(omp, options.wanted("a", Some("none"), None))
    == [#("thinking", "off")]
  assert options.changes(by_id, options.wanted("a", Some("none"), None))
    == [#("thinking", "off")]
  // A level the agent does not list is still skipped.
  assert options.changes(by_id, options.wanted("a", Some("low"), None)) == []
  let assert Ok(option) = options.named(omp, options.thought_level)
  assert options.levels(option) == ["none", "auto", "low", "high", "max"]
  // An option that is the thought level by its id comes before one that
  // only shares the category.
  let both = [
    ConfigOption("depth", "Depth", "thought_level", "x", []),
    ConfigOption("thought_level", "Thinking", "", "low", []),
  ]
  let assert Ok(ConfigOption(id: "thought_level", ..)) =
    options.named(both, options.thought_level)
  // The category alone names it, whatever the agent calls the option.
  let assert Ok(ConfigOption(id: "depth", ..)) =
    options.named(list.take(both, 1), options.thought_level)
  assert options.named(omp, "mode") == Error(Nil)
}

pub fn an_option_the_agent_does_not_report_is_left_alone_test() -> Nil {
  assert options.changes([], options.wanted("b", Some("high"), Some("plan")))
    == []
}

fn value() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("x"), [
    qcheck.return("y"),
    qcheck.return("z"),
  ])
}

fn reported() -> qcheck.Generator(List(wire.ConfigOption)) {
  let option = fn(id) {
    use current, offered, present <- qcheck.map3(
      value(),
      qcheck.generic_list(value(), qcheck.bounded_int(0, 3)),
      qcheck.bool(),
    )
    case present {
      True -> [
        ConfigOption(id, id, "", current, list.map(offered, Choice(_, ""))),
      ]
      False -> []
    }
  }
  use model, level, mode <- qcheck.map3(
    option("model"),
    option("thought_level"),
    option("mode"),
  )
  list.flatten([model, level, mode])
}

pub fn setting_the_changes_leaves_nothing_to_change_test() -> Nil {
  use #(live, model, level, mode) <- albedo_property.run(
    200,
    qcheck.tuple4(
      reported(),
      value(),
      qcheck.option_from(value()),
      qcheck.option_from(value()),
    ),
  )
  let wanted = options.wanted(model, level, mode)
  let changes = options.changes(live, wanted)
  list.each(changes, fn(change) {
    let assert Ok(option) =
      list.find(live, fn(option) { option.id == change.0 })
    assert option.current != change.1
    assert list.contains(wanted, Wanted(change.0, change.1, True))
      || list.contains(wanted, Wanted(change.0, change.1, False))
  })
  let settled =
    list.fold(changes, live, fn(live, change) {
      options.applied(live, change.0, change.1)
    })
  assert options.changes(settled, wanted) == []
}
