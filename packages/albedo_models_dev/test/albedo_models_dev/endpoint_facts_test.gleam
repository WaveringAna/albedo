//// The endpoint's own /models facts: saved beside the list, read back with
//// both modalities and efforts, and older modality-only files still load.
//// lookup() keeps the endpoint's efforts while models.dev fills the rest.

import albedo_bytes/ids
import albedo_env
import albedo_file
import albedo_model as types
import albedo_models_dev/endpoint_models
import albedo_openai/catalog
import exception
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
    [#("claude/claude-opus-5-5", catalog.Limit(Some(65_536), Some(65_528)))],
  )
  let assert Some(saved) = endpoint_models.read_facts(home, endpoint)
  let assert Ok(facts) = dict.get(saved, "claude/claude-opus-5-5")
  assert facts
    == endpoint_models.ModelFact(
      ["text", "image"],
      ["low", "medium", "high"],
      Some(65_536),
      Some(65_528),
    )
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
  assert facts == endpoint_models.ModelFact(["text", "image"], [], None, None)
}

pub fn lookup_returns_endpoint_efforts_and_models_dev_context_test() -> Nil {
  use home <- with_home
  endpoint_models.save_facts(
    home,
    endpoint,
    [#("claude/claude-opus-5-5", ["text", "image"])],
    [#("claude/claude-opus-5-5", ["low", "medium", "high", "xhigh", "max"])],
    [],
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

pub fn endpoint_stated_window_and_output_override_models_dev_test() -> Nil {
  use home <- with_home
  endpoint_models.save_facts(
    home,
    endpoint,
    [#("claude/claude-opus-5-5", ["text", "image"])],
    [#("claude/claude-opus-5-5", ["low", "medium", "high"])],
    [#("claude/claude-opus-5-5", catalog.Limit(Some(65_536), Some(65_528)))],
  )
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "models.json"),
      bit_array.from_string(catalog),
    )
  let assert Some(info) =
    endpoint_models.lookup("openai", "claude/claude-opus-5-5", Some(endpoint))
  assert info.context_tokens == Some(65_536)
  assert info.max_context_tokens == Some(65_536)
  assert info.max_output_tokens == Some(65_528)
}

pub fn limits_read_the_context_and_output_names_servers_use_test() -> Nil {
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"qwen4-35b-a3b\",\"max_model_len\":65536,\"context_length\":65536,\"limit\":{\"context\":65536,\"output\":65528},\"meta\":{\"n_ctx\":65536}},{\"id\":\"vllm\",\"max_model_len\":32768},{\"id\":\"openrouter\",\"context_length\":262144,\"top_provider\":{\"max_completion_tokens\":32768}},{\"id\":\"llama\",\"meta\":{\"n_ctx\":8192,\"n_ctx_train\":131072}},{\"id\":\"train-only\",\"meta\":{\"n_ctx_train\":131072}},{\"id\":\"plain\"}]}",
    )
  assert catalog.limits(body)
    == [
      #("qwen4-35b-a3b", catalog.Limit(Some(65_536), Some(65_528))),
      #("vllm", catalog.Limit(Some(32_768), None)),
      #("openrouter", catalog.Limit(Some(262_144), Some(32_768))),
      #("llama", catalog.Limit(Some(8192), None)),
    ]
}

pub fn lemonade_and_openwebui_rows_preserve_context_length_and_vision_label_test() -> Nil {
  use home <- with_home
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"Mistral-5-Nano-Gufo\",\"context_length\":262144,\"max_context_window\":1048576,\"labels\":[\"chat\",\"reasoning\",\"vision\",\"tool-calling\",\"mtp\"],\"info\":{\"meta\":{\"capabilities\":{\"vision\":true}}}},{\"id\":\"Qwen3.8-Flash-Next-Halogen\",\"context_length\":262144,\"labels\":[\"chat\",\"reasoning\"]}]}",
    )
  endpoint_models.save_facts(
    home,
    endpoint,
    catalog.input_modalities(body),
    catalog.efforts(body),
    catalog.limits(body),
  )
  let assert Some(gufo) =
    endpoint_models.lookup("openai", "Mistral-5-Nano-Gufo", Some(endpoint))
  assert gufo.context_tokens == Some(262_144)
  assert gufo.max_context_tokens == Some(262_144)
  assert gufo.input_modalities == ["text", "image"]
  assert gufo.efforts == []

  let assert Some(halogen) =
    endpoint_models.lookup(
      "openai",
      "Qwen3.8-Flash-Next-Halogen",
      Some(endpoint),
    )
  assert halogen.context_tokens == Some(262_144)
  assert halogen.input_modalities == []
}

pub fn only_agent_providers_list_proxy_agents_with_their_efforts_test() -> Nil {
  use home <- with_home
  let body =
    bit_array.from_string(
      "{\"data\":[{\"id\":\"plain\"}],\"acp\":[{\"id\":\"acp:generic/a/image-model\",\"efforts\":[\"high\"]},{\"id\":\"bad\"}]}",
    )
  let id = "acp:generic/a/image-model"
  assert endpoint_models.listed(home, endpoint, body, None) == Ok(["plain"])
  assert endpoint_models.listed(
      home,
      endpoint,
      body,
      Some(fn(model) { model == id }),
    )
    == Ok([id, "plain"])
  let assert Some(facts) = endpoint_models.read_facts(home, endpoint)
  let assert Ok(agent) = dict.get(facts, id)
  assert agent.efforts == ["high"]
}

/// Runs `body` with `ALBEDO_HOME` at a fresh directory, restoring the
/// previous value and removing the directory however `body` ends.
fn with_home(body: fn(String) -> a) -> a {
  let previous = albedo_env.lookup("ALBEDO_HOME")
  let home = "/tmp/albedo-openai-facts-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  albedo_env.set("ALBEDO_HOME", home)
  use <- exception.defer(fn() {
    case previous {
      Some(prev) -> albedo_env.set("ALBEDO_HOME", prev)
      None -> albedo_env.unset("ALBEDO_HOME")
    }
    let _ = albedo_file.delete_tree(home)
    Nil
  })
  body(home)
}
