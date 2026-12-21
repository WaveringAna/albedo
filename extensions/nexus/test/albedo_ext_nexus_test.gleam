import albedo_ext_nexus/tiers
import albedo_sdk/extension
import gleam/list
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn family_reads_router_tiers_test() -> Nil {
  let fireworks = tiers.Family("fireworks", _)
  assert tiers.family("accounts/fireworks/models/deepseek-v4p1-flash-1214")
    == #(fireworks("deepseek-v4p1-flash-1214"), "standard")
  assert tiers.family(
      "accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast",
    )
    == #(fireworks("deepseek-v4p1-flash-1214"), "ultrafast")
  assert tiers.family(
      "accounts/fireworks/routers/deepseek-v4p1-flash-1214-us-spot",
    )
    == #(fireworks("deepseek-v4p1-flash-1214"), "us-spot")
  assert tiers.family("accounts/fireworks/routers/spot-deepseek-v4-flash")
    == #(fireworks("deepseek-v4-flash"), "spot")
  Nil
}

pub fn family_reads_no_tier_outside_a_router_path_test() -> Nil {
  assert tiers.family("accounts/fireworks/models/qwen3-coder-fast")
    == #(tiers.Family("fireworks", "qwen3-coder-fast"), "standard")
  assert tiers.family("firerouter/auto-fast")
    == #(
      tiers.Family("firerouter/auto-fast", "firerouter/auto-fast"),
      "standard",
    )
  Nil
}

pub fn coalesce_keeps_one_id_per_family_test() -> Nil {
  assert tiers.coalesce(
      [
        "accounts/fireworks/routers/glm-5-ultrafast",
        "accounts/fireworks/routers/glm-5",
        "accounts/fireworks/models/glm-5",
        "accounts/fireworks/routers/spot-glm-5",
        "accounts/fireworks/routers/kimi-k2-us-spot",
        "accounts/fireworks/routers/kimi-k2-flex",
        "accounts/other/routers/glm-5-fast",
        "accounts/fireworks/models/qwen3-coder-fast",
        "accounts/fireworks/models/qwen3-coder",
        "firerouter/auto",
      ],
      [],
    )
    == [
      "accounts/fireworks/models/glm-5",
      "accounts/fireworks/routers/kimi-k2-flex",
      "accounts/other/routers/glm-5-fast",
      "accounts/fireworks/models/qwen3-coder-fast",
      "accounts/fireworks/models/qwen3-coder",
      "firerouter/auto",
    ]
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

pub fn coalesce_shows_a_kept_id_for_its_family_test() -> Nil {
  let ids = [
    "accounts/fireworks/models/glm-5",
    "accounts/fireworks/routers/glm-5-ultrafast",
    "accounts/fireworks/routers/kimi-k2-flex",
  ]
  assert tiers.coalesce(ids, [
      "accounts/fireworks/routers/glm-5-ultrafast",
      "accounts/fireworks/routers/unlisted-fast",
    ])
    == [
      "accounts/fireworks/routers/glm-5-ultrafast",
      "accounts/fireworks/routers/kimi-k2-flex",
    ]
  Nil
}
