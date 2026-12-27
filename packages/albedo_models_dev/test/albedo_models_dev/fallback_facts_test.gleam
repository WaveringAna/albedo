//// Which side wins when a provider's own facts meet the models.dev row. The
//// defects: a catalog limit replacing one the provider stated, a fact the
//// provider left out staying unknown, or a default effort labelled with the
//// other side's source.

import albedo_bytes/ids
import albedo_env
import albedo_file
import albedo_model as types
import albedo_models_dev
import albedo_protect
import albedo_sdk/extension
import gleam/bit_array
import gleam/option.{None, Some}

const catalog =
  "{\"p\":{\"api\":\"https://p.example/v1\",\"env\":[\"P_KEY\"],\"models\":{\"m\":{\"id\":\"m\",\"name\":\"Catalog M\",\"limit\":{\"context\":200000,\"output\":32000},\"modalities\":{\"input\":[\"text\",\"image\"]},\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"low\",\"high\"]}]}}}}"

pub fn completing_a_model_fills_only_what_it_leaves_unstated_test() -> Nil {
  use <- with_catalog
  let info =
    extension.ModelInfo(
      ..extension.blank_model("m", "own"),
      context_tokens: Some(128_000),
      max_context_tokens: Some(1_000_000),
      input_modalities: ["text"],
      default_effort: Some(types.Low),
      default_effort_source: "albedo",
    )
  let completed =
    albedo_models_dev.complete_model(info, Some("https://p.example/v1"))

  assert completed.provider == "own"
  assert completed.context_tokens == Some(128_000)
  assert completed.max_context_tokens == Some(1_000_000)
  assert completed.input_modalities == ["text"]
  assert completed.default_effort == Some(types.Low)
  assert completed.default_effort_source == "albedo"

  assert completed.max_output_tokens == Some(32_000)
  assert completed.efforts == [types.Low, types.High]
  assert completed.display_name == Some("Catalog M")
  assert completed.endpoint == Some("https://p.example/v1")
  assert completed.environment == ["P_KEY"]
}

pub fn a_default_effort_falls_back_with_its_source_test() -> Nil {
  let fallback =
    extension.ModelInfo(
      ..extension.blank_model("catalog-id", "p"),
      default_effort: Some(types.High),
      default_effort_source: "albedo",
    )
  let merged =
    albedo_models_dev.with_fallback(
      extension.blank_model("own-id", ""),
      fallback,
      source: "both",
    )
  assert merged
    == extension.ModelInfo(..fallback, model: "own-id", source: "both")
  assert merged.context_tokens == None
}

/// Runs `body` with the catalog saved in a fresh `ALBEDO_HOME`, restoring the
/// previous value and removing the directory however `body` ends.
fn with_catalog(body: fn() -> a) -> a {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-fallback-facts-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "models.json"),
      bit_array.from_string(catalog),
    )
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(run: body, after: fn() {
    case previous {
      Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}
