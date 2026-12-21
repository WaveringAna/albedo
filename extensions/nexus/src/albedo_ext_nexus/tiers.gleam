import albedo_sdk/extension
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/result
import gleam/string

const standard = "standard"

const source = "the endpoint's /models list"

/// match `flex-spot` before `spot`
const suffixes = [
  "flex-spot", "us-spot", "ultrafast", "flex", "spot", "fast", "us",
]

pub type Member {
  Member(tier: String, model: String)
}

pub type Family {
  Family(namespace: String, base: String)
}

/// suffixes on `models/` paths belong to the model name
pub fn family(model: String) -> #(Family, String) {
  case string.split(model, "/") {
    ["accounts", account, "routers", name] -> {
      let #(base, tier) = router_name(name)
      #(Family(account, base), tier)
    }
    ["accounts", account, "models", name] -> #(Family(account, name), standard)
    _ -> #(Family(model, model), standard)
  }
}

fn router_name(name: String) -> #(String, String) {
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

/// an id in `keep` beats every other tier in its family, even the standard one.
pub fn coalesce(ids: List(String), keep: List(String)) -> List(String) {
  let #(order, best) =
    list.fold(ids, #([], dict.new()), fn(found, id) {
      let #(order, best) = found
      let #(family, tier) = family(id)
      let member = Member(tier:, model: id)
      case dict.get(best, family) {
        Error(Nil) -> #([family, ..order], dict.insert(best, family, member))
        Ok(kept) ->
          case represents(member, kept, keep) {
            True -> #(order, dict.insert(best, family, member))
            False -> found
          }
      }
    })
  list.reverse(order)
  |> list.filter_map(fn(family) {
    dict.get(best, family) |> result.map(fn(member) { member.model })
  })
}

fn represents(member: Member, kept: Member, keep: List(String)) -> Bool {
  case list.contains(keep, member.model), list.contains(keep, kept.model) {
    True, False -> True
    False, True -> False
    _, _ ->
      case compare_tiers(member.tier, kept.tier) {
        order.Lt -> True
        order.Gt -> False
        order.Eq -> is_models_id(member.model) && !is_models_id(kept.model)
      }
  }
}

/// one id per tier: a `models/` id wins a tie, otherwise the first listed stays.
fn members(ids: List(String), model: String) -> List(Member) {
  let #(wanted, _) = family(model)
  ids
  |> list.filter_map(fn(id) {
    case family(id) {
      #(other, tier) if other == wanted -> Ok(Member(tier: tier, model: id))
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

pub fn offer(ids: List(String), model: String) -> extension.Tiers {
  case members(ids, model) {
    [] ->
      extension.TiersUnknown(
        "the endpoint's model list does not include " <> model,
      )
    [_only] -> {
      let #(_, chosen) = family(model)
      extension.Tiers(list: [], default: Some(chosen), source: source)
    }
    group -> {
      let #(_, chosen) = family(model)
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
