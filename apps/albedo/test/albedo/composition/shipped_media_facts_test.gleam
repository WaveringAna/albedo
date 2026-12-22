//// The shipped Fireworks count reaches every model on its host and no other.

import albedo_model as types
import albedo_sdk/media_facts
import albedo_sdk/model_facts
import albedo_sdk/priv
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

pub fn the_shipped_fireworks_count_covers_its_host_only_test() -> Nil {
  let assert Ok(text) = priv.read(["model-facts.json"])
  let assert Ok(raw) = json.parse_bits(text, decode.dynamic)
  let assert Ok(layer) = model_facts.validate_layer(raw)
  let table =
    model_facts.merge_layers([#("default", layer)])
    |> model_facts.decode_section("media", media_facts.entry_decoder(), [])
  let shipped = table.entries
  let fireworks = fn(model) {
    media_facts.facts(
      shipped,
      "some-profile",
      "https://api.fireworks.ai/inference/v1",
      model,
      True,
    )
  }
  assert { fireworks("accounts/fireworks/models/kimi-k2p5") }.max_images
    == Some(120)
  assert { fireworks("gemini-3-pro") }.max_images == Some(120)
  let elsewhere =
    media_facts.facts(shipped, "x", "https://example.com", "gemini-3-pro", True)
  assert { fireworks("gemini-3-pro") }.fidelity == elsewhere.fidelity
  assert elsewhere.fidelity != types.full_fidelity
  let other_host = fn(endpoint) {
    media_facts.facts(shipped, "openai", endpoint, "any-model", True)
  }
  assert { other_host("https://fireworks.ai.example.com/v1") }.max_images
    == None
  assert { other_host("https://api.openai.com/v1") }.max_images == None
}
