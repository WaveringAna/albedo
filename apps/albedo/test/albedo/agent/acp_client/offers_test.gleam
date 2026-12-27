//// What an agent's options teach about a profile, and what is kept of it.

import albedo/agent/acp_client/offers.{Offers}
import albedo/agent/acp_client/wire.{Choice, ConfigOption}
import albedo/support/scratch
import albedo_file
import albedo_model as types
import albedo_protect
import gleam/dict
import gleam/list
import gleam/option.{None, Some}

fn nothing() -> offers.Offers {
  Offers(["agy", "acp"], [], dict.new())
}

/// The options an agent reports while its conversation is on `model`, which
/// takes `levels`.
fn reported(model: String, levels: List(String)) -> List(wire.ConfigOption) {
  let choices = list.map(_, fn(value) { Choice(value, value) })
  [
    ConfigOption("mode", "Mode", "mode", "default", choices(["default"])),
    ConfigOption("model", "Model", "model", model, [
      Choice("neon", "Neon 4"),
      Choice("carbon", "Carbon 4"),
    ]),
    ConfigOption("thought_level", "Thinking", "", "low", choices(levels)),
  ]
}

pub fn options_teach_the_models_and_the_levels_of_the_model_in_use_test() -> Nil {
  let first = offers.learned(nothing(), reported("neon", ["low", "high"]))
  assert first.models
    == [Choice("neon", "Neon 4"), Choice("carbon", "Carbon 4")]
  assert first.levels == dict.from_list([#("neon", ["low", "high"])])
  // Another model's levels are learned beside the first's, and a model's own
  // are replaced by what the agent says now.
  let both = offers.learned(first, reported("carbon", ["low"]))
  assert both.levels
    == dict.from_list([#("neon", ["low", "high"]), #("carbon", ["low"])])
  let again = offers.learned(both, reported("neon", ["medium"]))
  assert dict.get(again.levels, "neon") == Ok(["medium"])
  // Options that name no models, or none at all, teach nothing.
  assert offers.learned(both, []) == both
  assert offers.learned(both, [
      ConfigOption("thought_level", "Thinking", "", "low", []),
    ])
    == both
}

pub fn a_model_the_agent_dropped_takes_its_levels_with_it_test() -> Nil {
  let known =
    Offers(
      ["agy", "acp"],
      [Choice("gone", "gone")],
      dict.from_list([#("gone", ["low"])]),
    )
  let next = offers.learned(known, reported("neon", ["high"]))
  assert next.levels == dict.from_list([#("neon", ["high"])])
  assert next.command == ["agy", "acp"]
}

pub fn a_model_takes_the_accepted_efforts_its_agent_listed_test() -> Nil {
  let accepted = [types.Low, types.Medium, types.High, types.XHigh]
  let known =
    Offers(
      [],
      [],
      dict.from_list([#("neon", ["minimal", "low", "high"]), #("none", [])]),
    )
  assert offers.efforts(known, "neon", accepted) == [types.Low, types.High]
  assert offers.efforts(known, "none", accepted) == []
  // A model no conversation was set to takes what the agent listed for the
  // others, and what the profile accepts when it listed nothing at all.
  assert offers.efforts(known, "carbon", accepted) == [types.Low, types.High]
  assert offers.efforts(nothing(), "carbon", accepted) == accepted
}

// `omp` calls the option `thinking` and its lowest level `off`: the levels
// are kept under the names efforts have.
pub fn levels_are_learned_under_any_agent_s_name_for_them_test() -> Nil {
  let choices = list.map(_, fn(value) { Choice(value, value) })
  let learned =
    offers.learned(nothing(), [
      ConfigOption("model", "Model", "model", "flash", choices(["flash"])),
      ConfigOption(
        "thinking",
        "Thinking",
        "thought_level",
        "auto",
        choices(["off", "auto", "high", "max"]),
      ),
    ])
  assert learned.levels
    == dict.from_list([#("flash", ["none", "auto", "high", "max"])])
  assert offers.efforts(learned, "flash", [
      types.NoReasoning,
      types.Low,
      types.High,
      types.Max,
    ])
    == [types.NoReasoning, types.High, types.Max]
}

pub fn what_was_learned_is_kept_by_profile_and_command_test() -> Nil {
  let home = scratch.directory("albedo-offers-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let command = ["agy", "acp"]
  assert offers.read(home, "agy", command) == None
  // Options that name no models leave nothing to keep.
  assert offers.record(home, "agy", command, []) == Ok(Nil)
  assert offers.read(home, "agy", command) == None

  let assert Ok(Nil) =
    offers.record(home, "agy", command, reported("neon", ["low", "high"]))
  let assert Ok(Nil) =
    offers.record(home, "agy", command, reported("carbon", ["low"]))
  let assert Some(kept) = offers.read(home, "agy", command)
  assert kept
    == Offers(
      command,
      [Choice("neon", "Neon 4"), Choice("carbon", "Carbon 4")],
      dict.from_list([#("neon", ["low", "high"]), #("carbon", ["low"])]),
    )
  // Another profile has learned nothing, and another command is another
  // agent, whose record starts over.
  assert offers.read(home, "other", command) == None
  assert offers.read(home, "agy", ["other-agent"]) == None
  let assert Ok(Nil) =
    offers.record(home, "agy", ["other-agent"], reported("neon", ["high"]))
  assert offers.read(home, "agy", command) == None
  let assert Some(replaced) = offers.read(home, "agy", ["other-agent"])
  assert replaced.levels == dict.from_list([#("neon", ["high"])])

  // A file written for another profile, as a case-folding file system can
  // hand over, or one this module did not write, reads as nothing.
  let assert Ok(Some(bytes)) =
    albedo_file.read_optional(home <> "/acp/models/agy.json")
  let assert Ok(Nil) =
    albedo_file.replace(
      home <> "/acp/models/copied.json",
      bytes,
      sync: False,
      mode: None,
    )
  let assert Ok(Nil) =
    albedo_file.replace(
      home <> "/acp/models/broken.json",
      <<"{":utf8>>,
      sync: False,
      mode: None,
    )
  assert offers.read(home, "broken", command) == None
  assert offers.read(home, "copied", ["other-agent"]) == None
}
