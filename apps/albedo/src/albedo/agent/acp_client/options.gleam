//// The settings albedo asks of an agent's conversation: which of them differ
//// from what the agent reports, and so need a `session/set_config_option`.

import albedo/agent/acp_client/wire.{type ConfigOption}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// One setting to hold a conversation to. A `required` one is sent whenever
/// it differs, so an agent that does not take the value refuses it and the
/// turn fails with what the agent said. One that is not is sent only when the
/// agent lists the value among the option's choices.
pub type Wanted {
  Wanted(option: String, value: String, required: Bool)
}

/// What a session asks of its agent: its model, the thought level of its
/// effort, and its profile's mode. None keeps the agent's own.
pub fn wanted(
  model: String,
  level: Option(String),
  mode: Option(String),
) -> List(Wanted) {
  let optional = fn(option, value, required) {
    case value {
      Some(value) -> [Wanted(option, value, required)]
      None -> []
    }
  }
  list.flatten([
    [Wanted("model", model, True)],
    optional(thought_level, level, False),
    optional("mode", mode, True),
  ])
}

/// The `#(option, value)` pairs to set, in `wanted`'s order, under the ids
/// the agent gives its options. An option the agent does not report is left
/// alone: it has no such setting.
pub fn changes(
  live: List(ConfigOption),
  wanted: List(Wanted),
) -> List(#(String, String)) {
  list.filter_map(wanted, fn(want) {
    use option <- result.try(named(live, want.option))
    let value = case want.option == thought_level {
      True -> result.unwrap(level(option, want.value), want.value)
      False -> want.value
    }
    let offered = list.any(option.choices, fn(choice) { choice.value == value })
    case option.current == value, want.required || offered {
      False, True -> Ok(#(option.id, value))
      _, _ -> Error(Nil)
    }
  })
}

/// What albedo calls the option that says how hard the agent's model thinks.
pub const thought_level = "thought_level"

/// The option of `live` albedo calls `option`. Agents agree on `model` and
/// `mode`, and not on the thought level: `agy` gives it the id
/// `thought_level`, `omp` the id `thinking` in the category `thought_level`,
/// and Mistral Vibe the id and category `thinking`.
pub fn named(
  live: List(ConfigOption),
  option: String,
) -> Result(ConfigOption, Nil) {
  let by = fn(holds) { list.find(live, holds) }
  case option == thought_level {
    False -> by(fn(known) { known.id == option })
    True ->
      by(fn(known) { known.id == thought_level })
      |> result.lazy_or(fn() {
        by(fn(known) { known.category == thought_level })
      })
      |> result.lazy_or(fn() { by(fn(known) { known.id == "thinking" }) })
  }
}

/// The choice of the thought level `option` that an effort's `name` means:
/// the one spelled like it, and `off` for `none`.
fn level(option: ConfigOption, name: String) -> Result(String, Nil) {
  let offers = fn(value) {
    list.find(option.choices, fn(choice) { choice.value == value })
    |> result.map(fn(choice) { choice.value })
  }
  case name {
    "none" -> result.lazy_or(offers("none"), fn() { offers("off") })
    _ -> offers(name)
  }
}

/// The efforts the thought level `option` offers, by the names albedo
/// spells them with. A choice that is no effort of albedo's, such as
/// `auto`, stays as the agent spells it and matches none.
pub fn levels(option: ConfigOption) -> List(String) {
  list.map(option.choices, fn(choice) {
    case choice.value {
      "off" -> "none"
      value -> value
    }
  })
}

/// `live` after the agent accepted `value` for `option` without reporting
/// its options again.
pub fn applied(
  live: List(ConfigOption),
  option: String,
  value: String,
) -> List(ConfigOption) {
  list.map(live, fn(known) {
    case known.id == option {
      True -> wire.ConfigOption(..known, current: value)
      False -> known
    }
  })
}
