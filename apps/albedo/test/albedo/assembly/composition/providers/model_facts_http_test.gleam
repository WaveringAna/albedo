//// Local model-facts.json entries for custom OpenAI-compatible endpoints must
//// flow through GET /models, session effort resolution/validation, and route
//// image limits. Runs in an isolated VM so its ALBEDO_HOME never touches the
//// shared test home.

import albedo/assembly/composition/extensions
import albedo/http/configuration/http_resources
import albedo/runtime
import albedo/session/registry
import albedo/session/session_fixture
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo_env
import albedo_ext_anthropic_api/accounts
import albedo_ext_anthropic_api/extension as anthropic_api
import albedo_ext_models/extension as models_ext
import albedo_ext_nexus/extension as nexus
import albedo_ext_openai/extension as openai_ext
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/oauth_flows
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/json
import gleam/option.{None, Some}
import mist

pub fn model_facts_flow_through_models_route_and_effort_resolution_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  fresh_vm.run(
    "'albedo@assembly@composition@providers@model_facts_http_test':isolated_models_facts_flow()",
    [],
  )
}

pub fn isolated_models_facts_flow() -> Nil {
  let home = scratch.directory("albedo-models-facts-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  albedo_env.set("HOME", home)
  albedo_env.set("ALBEDO_HOME", home)
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"active\":\"openai\",\"providers\":{\"openai\":{\"extension\":\"openai\",\"baseUrl\":\"https://openwebui.narwhal-snapper.ts.net/api\",\"model\":\"Mistral-5-Nano-Gufo\",\"protocol\":\"chat_completions\"}}}",
    )
  let _ =
    scratch.write(
      home,
      "model-facts.json",
      "{\"version\":1,\"entries\":[{\"id\":\"mistral-5-nano-gufo\",\"match\":{\"extension\":\"openai\",\"host\":\"openwebui.narwhal-snapper.ts.net\",\"model\":\"Mistral-5-Nano-Gufo\"},\"context\":{\"tokens\":262144},\"reasoning\":{\"efforts\":[\"low\",\"high\",\"max\"],\"default\":\"high\"},\"modalities\":{\"input\":[\"text\",\"image\"]}},{\"id\":\"text-only-local\",\"match\":{\"extension\":\"openai\",\"host\":\"openwebui.narwhal-snapper.ts.net\",\"model\":\"Text-Only-Local\"},\"modalities\":{\"input\":[\"text\"]}}]}",
    )

  let loaded = [openai_ext.extension(), models_ext.extension()]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(loaded, ["openai", "models"]),
    )
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  session_fixture.initialise(host)
  let assert Ok(oauth) = oauth_flows.start()
  let config =
    registry.Config(
      home:,
      token: "secret",
      idle_ms: 1000,
      unload_ms: 1000,
      budget_kb: Some(1024),
      state_expiry_seconds: 60,
      image_retention_seconds: 60,
      tick_ms: 600_000,
      oauth:,
      halt: fn() { Nil },
    )
  let assert Ok(reg) =
    registry.start(config, host, process.new_name("models_facts_registry"))

  // GET /models?provider_profile=openai&model=Mistral-5-Nano-Gufo
  let req =
    request.new()
    |> request.set_method(http.Get)
    |> request.set_path("/models")
    |> request.set_query([
      #("provider_profile", "openai"),
      #("model", "Mistral-5-Nano-Gufo"),
    ])
    |> request.set_body(<<>>)
  let res = http_resources.models(config, reg.data, req)
  assert res.status == 200
  let assert mist.Bytes(tree) = res.body
  let assert Ok(body) = bit_array.to_string(bytes_tree.to_bit_array(tree))

  let model_decoder = {
    use id <- decode.field("id", decode.string)
    use efforts <- decode.field("efforts", decode.list(decode.string))
    use default_effort <- decode.field(
      "default_effort",
      decode.optional(decode.string),
    )
    use default_context <- decode.field(
      "default_context_tokens",
      decode.optional(decode.int),
    )
    use effective_context <- decode.field(
      "effective_context_tokens",
      decode.optional(decode.int),
    )
    use modalities <- decode.field(
      "input_modalities",
      decode.list(decode.string),
    )
    decode.success(#(
      id,
      efforts,
      default_effort,
      default_context,
      effective_context,
      modalities,
    ))
  }
  let assert Ok([item]) =
    json.parse(body, decode.at(["items"], decode.list(model_decoder)))
  assert item
    == #(
      "Mistral-5-Nano-Gufo",
      ["low", "high", "max"],
      Some("high"),
      Some(262_144),
      Some(262_144),
      ["text", "image"],
    )

  // Session effort validation and resolution read the same efforts and default.
  assert runtime.profile_efforts(
      host,
      home,
      "openai",
      "openai",
      "Mistral-5-Nano-Gufo",
    )
    == [types.Low, types.High, types.Max]
  assert runtime.resolve_effort(
      host,
      home,
      "openai",
      "openai",
      "Mistral-5-Nano-Gufo",
      Some("default"),
    )
    == Ok(Some(types.High))
  assert runtime.resolve_effort(
      host,
      home,
      "openai",
      "openai",
      "Mistral-5-Nano-Gufo",
      Some("inherit"),
    )
    == Ok(Some(types.High))
  assert runtime.resolve_effort(
      host,
      home,
      "openai",
      "openai",
      "Mistral-5-Nano-Gufo",
      Some("max"),
    )
    == Ok(Some(types.Max))

  // Route binding applies modalities from model-facts.json to image limits.
  let assert Ok(vision_upstream) =
    runtime.upstream(
      host,
      "",
      home,
      "openai",
      "openai",
      "Mistral-5-Nano-Gufo",
      types.ChatCompletions,
      Some("high"),
      None,
      False,
      None,
    )
  assert types.takes_pictures(vision_upstream.images)
  let assert Some(bound_info) = vision_upstream.model_info
  assert bound_info.input_modalities == ["text", "image"]
  assert bound_info.efforts == [types.Low, types.High, types.Max]

  let assert Ok(text_upstream) =
    runtime.upstream(
      host,
      "",
      home,
      "openai",
      "openai",
      "Text-Only-Local",
      types.ChatCompletions,
      None,
      None,
      False,
      None,
    )
  assert !types.takes_pictures(text_upstream.images)
}

const endpoint = "http://gateway.example/v1"

const listed = "nemotron-3-ultra-nvfp4"

const listing =
  "{\"data\":[
  {\"id\":\"nemotron-embed\",\"architecture\":{\"output_modalities\":[\"embedding\"]}},
  {\"id\":\"nemotron-3-ultra-nvfp4\",\"efforts\":[\"low\"],
   \"architecture\":{\"input_modalities\":[\"text\",\"image\"],\"output_modalities\":[\"text\"]}},
  {\"id\":\"glm-4.6\"}, {\"id\":\"gpt-4o-audio-preview\"},
  {\"id\":\"claude-sonnet-4-5\",\"efforts\":[\"low\",\"high\"]}
]}"

pub fn a_gateway_list_gives_other_families_their_own_efforts_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  fresh_vm.run(
    "'albedo@assembly@composition@providers@model_facts_http_test':isolated_gateway()",
    [],
  )
}

pub fn isolated_gateway() -> Nil {
  use home <- fresh_vm.with_home
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{\"gateway\":{\"extension\":\"anthropic-api\",\"baseUrl\":\""
        <> endpoint
        <> "\",\"apiKey\":\"fixture-key\",\"model\":\"claude-sonnet-4-5\"}}}",
    )
  let installed = [anthropic_api.extension(), nexus.extension()]

  let assert Ok(ids) =
    accounts.listed(home, endpoint, bit_array.from_string(listing))
  assert ids
    == [
      "claude-sonnet-4-5",
      "glm-4.6",
      "gpt-4o-audio-preview",
      listed,
    ]

  let assert Some(info) =
    extension.model_info(installed, "anthropic-api", listed, Some(endpoint))
  assert info.provider == "anthropic-api"
  assert info.efforts == [types.Low]
  assert info.input_modalities == ["text", "image"]

  let assert Some(other) =
    extension.model_info(installed, "anthropic-api", "glm-4.6", Some(endpoint))
  assert other.provider == "nexus"

  let assert Some(claude) =
    extension.model_info(
      installed,
      "anthropic-api",
      "claude-sonnet-4-5",
      Some(endpoint),
    )
  assert claude.provider == "anthropic"
  assert claude.source == "Anthropic API thinking policy"

  let assert Some(elsewhere) =
    extension.model_info(
      installed,
      "anthropic-api",
      listed,
      Some("http://other.example/v1"),
    )
  assert elsewhere.provider == "nexus"
}
