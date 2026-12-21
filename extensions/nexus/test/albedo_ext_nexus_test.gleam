import albedo_ext_nexus/tiers
import albedo_sdk/extension
import gleam/list
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn split_reads_router_tiers_test() -> Nil {
  assert tiers.split("accounts/fireworks/models/deepseek-v4p1-flash-1214")
    == #("deepseek-v4p1-flash-1214", "standard")
  assert tiers.split(
      "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast",
    )
    == #("deepseek-v4p1-flash-1214", "ultrafast")
  assert tiers.split(
      "accounts/fireworks/routers/deepseek-v4p1-flash-1214-us-spot",
    )
    == #("deepseek-v4p1-flash-1214", "us-spot")
  assert tiers.split("accounts/fireworks/routers/spot-deepseek-v4-flash")
    == #("deepseek-v4-flash", "spot")
  assert tiers.split("firerouter/auto") == #("auto", "standard")
  Nil
}

pub fn offer_lists_the_family_and_maps_tiers_test() -> Nil {
  let ids = [
    "accounts/fireworks/models/deepseek-v4p1-flash-1214",
    "accounts/fireworks/models/deepseek-v4p1-flash-1017",
    "accounts/fireworks/routers/deepseek-v4p1-flash-1214-flex",
    "accounts/fireworks/routers/deepseek-v4p1-flash-1214-flex-spot",
    "accounts/fireworks/routers/deepseek-v4p1-flash-1214-spot",
    "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast",
    "accounts/fireworks/routers/deepseek-v4p1-flash-1214-us-spot",
    "accounts/fireworks/routers/rune",
    "accounts/fireworks/models/rune",
  ]
  let model = "accounts/fireworks/models/deepseek-v4p1-flash-1214"
  let assert extension.Tiers(offered, default, _) = tiers.offer(ids, model)
  assert default == Some("standard")
  assert list.map(offered, fn(item) { item.id })
    == ["standard", "flex", "flex-spot", "spot", "ultrafast", "us-spot"]
  assert tiers.model_for(ids, model, "ultrafast")
    == Ok("accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast")
  assert tiers.model_for(
      ids,
      "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast",
      "standard",
    )
    == Ok(model)
  // models/ wins the standard tier over a router with the same base
  assert tiers.model_for(ids, "accounts/fireworks/routers/rune", "standard")
    == Ok("accounts/fireworks/models/rune")
  assert tiers.model_for(ids, model, "max")
    == Error("this model does not offer the tier max")
  Nil
}

pub fn a_single_variant_offers_no_choice_test() -> Nil {
  let ids = [
    "accounts/fireworks/models/rune",
    "accounts/fireworks/routers/rune",
  ]
  let assert extension.Tiers(offered, default, _) =
    tiers.offer(ids, "accounts/fireworks/models/rune")
  assert offered == []
  assert default == Some("standard")
  Nil
}

pub fn an_unknown_model_is_unknown_test() -> Nil {
  let ids = ["accounts/fireworks/models/rune"]
  let assert extension.TiersUnknown(_) =
    tiers.offer(ids, "accounts/fireworks/models/other")
  Nil
}
