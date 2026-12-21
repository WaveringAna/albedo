//// Fireworks router tiers: one base model served through router paths such as
//// `accounts/fireworks/routers/<name>-ultrafast` or `spot-<name>`. The
//// endpoint's `/models` list is the only authority for which variants exist.

import albedo_sdk/extension
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string

const standard = "standard"

const source = "the endpoint's /models list"

/// Tier tokens a router path may add, longest first so a compound suffix is
/// read whole.
const suffixes = [
  "flex-spot", "us-spot", "ultrafast", "flex", "spot", "fast", "us",
]

/// One selectable tier of a base model: the tier id a session stores and the
/// endpoint model id that serves it.
pub type Member {
  Member(tier: String, model: String)
}

/// The tier a model id names and the base name it belongs to. A plain model
/// id names the standard tier; `spot-` may lead a router name and a listed
/// suffix may end one.
pub fn split(model: String) -> #(String, String) {
  let name = case string.split(model, "/") {
    [] -> model
    parts -> list.last(parts) |> result.unwrap(model)
  }
  let #(name, prefix_tier) = case string.starts_with(name, "spot-") {
    True -> #(string.remove_prefix(name, "spot-"), Some("spot"))
    False -> #(name, None)
  }
  let #(base, suffix_tier) = case
    list.find(suffixes, fn(suffix) { string.ends_with(name, "-" <> suffix) })
  {
    Ok(suffix) -> #(string.remove_suffix(name, "-" <> suffix), Some(suffix))
    Error(Nil) -> #(name, None)
  }
  let tier = case prefix_tier, suffix_tier {
    Some(found), _ -> found
    None, Some(found) -> found
    None, None -> standard
  }
  #(base, tier)
}

/// Every variant the endpoint lists for `model`'s base, one per tier id, in
/// display order. A `models/` id wins over a router with the same tier.
fn members(ids: List(String), model: String) -> List(Member) {
  let #(base, _) = split(model)
  ids
  |> list.filter_map(fn(id) {
    case split(id) {
      #(other, tier) if other == base -> Ok(Member(tier: tier, model: id))
      _ -> Error(Nil)
    }
  })
  |> one_per_tier
  |> list.sort(fn(a, b) { compare_tiers(a.tier, b.tier) })
}

fn one_per_tier(members: List(Member)) -> List(Member) {
  dict.fold(
    list.fold(members, dict.new(), fn(found, member) {
      case dict.get(found, member.tier) {
        Error(Nil) -> dict.insert(found, member.tier, member)
        Ok(existing) ->
          case is_models_id(member.model) && !is_models_id(existing.model) {
            True -> dict.insert(found, member.tier, member)
            False -> found
          }
      }
    }),
    [],
    fn(found, _, member) { [member, ..found] },
  )
}

fn is_models_id(model: String) -> Bool {
  string.contains(model, "/models/")
}

fn compare_tiers(a: String, b: String) -> order.Order {
  case a == b, a == standard, b == standard {
    True, _, _ -> order.Eq
    _, True, _ -> order.Lt
    _, _, True -> order.Gt
    _, _, _ -> string.compare(a, b)
  }
}

/// The tiers `model` can be sent as, from the endpoint's list. A base with a
/// single variant offers no choice.
pub fn offer(ids: List(String), model: String) -> extension.Tiers {
  case members(ids, model) {
    [] ->
      extension.TiersUnknown(
        "the endpoint's model list does not include " <> model,
      )
    [_only] -> {
      let #(_, chosen) = split(model)
      extension.Tiers(list: [], default: Some(chosen), source: source)
    }
    group -> {
      let #(_, chosen) = split(model)
      extension.Tiers(
        list: list.map(group, fn(member) {
          extension.Tier(
            id: member.tier,
            label: string.replace(member.tier, "-", " "),
            detail: None,
          )
        }),
        default: Some(chosen),
        source: source,
      )
    }
  }
}

/// The endpoint model id that serves `tier` for `model`'s base.
pub fn model_for(
  ids: List(String),
  model: String,
  tier: String,
) -> Result(String, String) {
  case
    members(ids, model)
    |> list.find(fn(member) { member.tier == tier })
  {
    Ok(member) -> Ok(member.model)
    Error(Nil) -> Error("this model does not offer the tier " <> tier)
  }
}
