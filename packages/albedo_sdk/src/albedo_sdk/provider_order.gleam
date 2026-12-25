//// The user's order over one kind of provider, kept in a section of
//// extensions.json as `order` (names, first tried first) and `off` (names
//// never tried). A provider the order leaves out follows the named ones, in
//// the order the caller lists them.

import albedo_sdk/settings
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

pub type Preference {
  Preference(order: List(String), off: List(String))
}

/// One provider in the user's order, and whether it is tried.
pub type Ranked(provider) {
  Ranked(provider: provider, on: Bool)
}

pub type Refusal {
  Unknown
  Unsaved(reason: String)
}

pub type Change {
  Up
  Down
  Toggle
}

/// Which saved order this is: the section of extensions.json that holds it,
/// and what each provider in it is saved as.
pub type Order(provider) {
  Order(
    section: String,
    label: String,
    category: settings.Category,
    name: fn(provider) -> String,
  )
}

fn section(order: Order(provider)) -> settings.Section(Preference) {
  settings.section(
    order.section,
    order.label,
    order.category,
    [],
    {
      use order <- decode.optional_field(
        "order",
        [],
        decode.list(decode.string),
      )
      use off <- decode.optional_field("off", [], decode.list(decode.string))
      decode.success(Preference(order, off))
    },
    Ok,
  )
}

pub fn load(order: Order(provider)) -> Result(Preference, String) {
  settings.load_section(section(order))
}

pub fn ranked(
  order: Order(provider),
  providers: List(provider),
  preference: Preference,
) -> List(Ranked(provider)) {
  let named =
    preference.order
    |> list.unique
    |> list.filter_map(fn(name) {
      list.find(providers, fn(provider) { order.name(provider) == name })
    })
  let rest =
    list.filter(providers, fn(provider) {
      !list.contains(preference.order, order.name(provider))
    })
  list.append(named, rest)
  |> list.map(fn(provider) {
    Ranked(provider, !list.contains(preference.off, order.name(provider)))
  })
}

/// The providers in the order a search tries them.
pub fn tried(ranked: List(Ranked(provider))) -> List(provider) {
  ranked
  |> list.filter(fn(entry) { entry.on })
  |> list.map(fn(entry) { entry.provider })
}

/// Apply one change against the saved preference under the settings lock.
pub fn apply(
  order: Order(provider),
  providers: List(provider),
  name: String,
  change: Change,
) -> Result(List(Ranked(provider)), Refusal) {
  use _ <- result.try(
    list.find(providers, fn(provider) { order.name(provider) == name })
    |> result.replace_error(Unknown),
  )
  settings.update(section(order), encode, fn(prior) {
    Ok(changed(order, prior, providers, name, change))
  })
  |> result.map(ranked(order, providers, _))
  |> result.map_error(Unsaved)
}

/// The preference after `change` to the provider `name`, among the
/// `providers` installed now. A provider not installed keeps its place in the
/// saved order and its saved off switch.
pub fn changed(
  order: Order(provider),
  prior: Preference,
  providers: List(provider),
  name: String,
  change: Change,
) -> Preference {
  let current = ranked(order, providers, prior)
  let index =
    current
    |> list.take_while(fn(entry) { order.name(entry.provider) != name })
    |> list.length
  let next = case change {
    Up -> swap(current, index - 1)
    Down -> swap(current, index)
    Toggle ->
      list.map(current, fn(entry) {
        case order.name(entry.provider) == name {
          True -> Ranked(..entry, on: !entry.on)
          False -> entry
        }
      })
  }
  preference_for(order, prior, next)
}

/// `ranked` with the entries at `index` and `index + 1` traded places; the
/// same list when either is out of range.
fn swap(ranked: List(Ranked(provider)), index: Int) -> List(Ranked(provider)) {
  case index < 0, list.split(ranked, index) {
    False, #(before, [first, second, ..after]) ->
      list.flatten([before, [second, first], after])
    _, _ -> ranked
  }
}

fn preference_for(
  order: Order(provider),
  prior: Preference,
  ranked: List(Ranked(provider)),
) -> Preference {
  let names = list.map(ranked, fn(entry) { order.name(entry.provider) })
  let saved = replace_visible(prior.order, names, names)
  let hidden_off =
    list.filter(prior.off, fn(name) { !list.contains(names, name) })
  let selected_off =
    ranked
    |> list.filter(fn(entry) { !entry.on })
    |> list.map(fn(entry) { order.name(entry.provider) })
  Preference(saved, list.append(hidden_off, selected_off))
}

fn encode(preference: Preference) -> List(settings.Edit) {
  [
    settings.Set("order", json.array(preference.order, json.string)),
    settings.Set("off", json.array(preference.off, json.string)),
  ]
}

// Replace visible slots in the saved order. Hidden providers keep their
// positions.
fn replace_visible(
  prior: List(String),
  remaining: List(String),
  visible: List(String),
) -> List(String) {
  case prior {
    [] -> remaining
    [name, ..rest] ->
      case list.contains(visible, name) {
        False -> [name, ..replace_visible(rest, remaining, visible)]
        True ->
          case remaining {
            [next, ..tail] -> [next, ..replace_visible(rest, tail, visible)]
            [] -> replace_visible(rest, [], visible)
          }
      }
  }
}
