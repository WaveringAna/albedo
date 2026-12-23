//// The shipped Fireworks count reaches every model on its host and no other,
//// and the Claude one reaches the models with a 200k window on any route.

import albedo_model as types
import albedo_sdk/media_facts
import albedo_sdk/model_facts
import albedo_sdk/priv
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

fn shipped_entries() -> List(media_facts.Entry) {
  let assert Ok(text) = priv.read(["model-facts.json"])
  let assert Ok(raw) = json.parse_bits(text, decode.dynamic)
  let assert Ok(layer) = model_facts.validate_layer(raw)
  let table =
    model_facts.merge_layers([#("default", layer)])
    |> model_facts.decode_section("media", media_facts.entry_decoder(), [])
  table.entries
}

pub fn the_shipped_claude_count_covers_the_200k_models_only_test() -> Nil {
  let shipped = shipped_entries()
  let count = fn(model) {
    media_facts.facts(shipped, "x", "https://example.com", model, False).max_images
  }
  assert count("claude-haiku-4-5-20251001") == Some(100)
  assert count("claude/claude-opus-4-5-20251101") == Some(100)
  assert count("claude-haiku-5-5") == None
  assert count("claude/claude-opus-5-6") == None
}

pub fn the_shipped_fireworks_count_covers_its_host_only_test() -> Nil {
  let shipped = shipped_entries()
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
