//// The endpoint's own /models facts: saved beside the list, read back with
//// both modalities and efforts, and older modality-only files still load.
//// lookup() keeps the endpoint's efforts while models.dev fills the rest.

import albedo_bytes/ids
import albedo_env
import albedo_file
import albedo_model as types
import albedo_models_dev/endpoint_models
import albedo_protect
import gleam/bit_array
import gleam/dict
import gleam/option.{None, Some}

const endpoint = "http://100.64.0.16:4318/v1"

const catalog =
  "{\"anthropic\":{\"api\":\"https://api.anthropic.com/v1\",\"models\":{\"claude-opus-5-5\":{\"id\":\"claude-opus-5-5\",\"limit\":{\"context\":200000,\"output\":32000},\"modalities\":{\"input\":[\"text\",\"image\"]}}}}}"

pub fn saving_and_reading_facts_round_trips_test() -> Nil {
  use home <- with_home
  endpoint_models.save_facts(
    home,
    endpoint,
    [#("claude/claude-opus-5-5", ["text", "image"])],
    [#("claude/claude-opus-5-5", ["low", "medium", "high"])],
  )
  let assert Some(saved) = endpoint_models.read_facts(home, endpoint)
  let assert Ok(facts) = dict.get(saved, "claude/claude-opus-5-5")
  assert facts
    == endpoint_models.ModelFact(["text", "image"], ["low", "medium", "high"])
}

pub fn older_modality_only_files_load_without_efforts_test() -> Nil {
  use home <- with_home
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, endpoint_models.facts_file(endpoint)),
      bit_array.from_string("{\"claude/claude-opus-5-5\":[\"text\",\"image\"]}"),
    )
  let assert Some(saved) = endpoint_models.read_facts(home, endpoint)
  let assert Ok(facts) = dict.get(saved, "claude/claude-opus-5-5")
  assert facts == endpoint_models.ModelFact(["text", "image"], [])
}

pub fn lookup_returns_endpoint_efforts_and_models_dev_context_test() -> Nil {
  use home <- with_home
  endpoint_models.save_facts(
    home,
    endpoint,
    [#("claude/claude-opus-5-5", ["text", "image"])],
    [#("claude/claude-opus-5-5", ["low", "medium", "high", "xhigh", "max"])],
  )
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "models.json"),
      bit_array.from_string(catalog),
    )
  let assert Some(info) =
    endpoint_models.lookup("openai", "claude/claude-opus-5-5", Some(endpoint))
  assert info.context_tokens == Some(200_000)
  assert info.max_output_tokens == Some(32_000)
  assert info.input_modalities == ["text", "image"]
  assert info.efforts
    == [types.Low, types.Medium, types.High, types.XHigh, types.Max]
}

/// Runs `body` with `ALBEDO_HOME` at a fresh directory, restoring the
/// previous value and removing the directory however `body` ends.
fn with_home(body: fn(String) -> a) -> a {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-openai-facts-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  albedo_env.set("ALBEDO_HOME", home)
  albedo_protect.finally(run: fn() { body(home) }, after: fn() {
    case previous {
      Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}
