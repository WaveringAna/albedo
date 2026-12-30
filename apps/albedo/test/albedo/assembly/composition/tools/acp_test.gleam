//// An `acp` profile resolved through the runtime, from `config.json` to the
//// agent a session's turns would run through. The extension's catalog reads
//// the process-wide home, and a launch reads the environment, so the fixture
//// runs in its own VM. It catches a profile that resolves to the wrong
//// program, model list, effort or fallback, which the package tests cannot
//// see past the extension boundary.

import albedo/assembly/composition/extensions
import albedo/runtime
import albedo/session/history/session_provider.{AgentChoice}
import albedo/session/session_fixture
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo_env
import albedo_ext_acp
import albedo_ext_albedo_proxy
import albedo_model as types
import albedo_openai
import albedo_ports
import albedo_property
import albedo_sdk/extension
import albedo_sdk/profiles
import albedo_sdk/session_info
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const config =
  "{\"active\":\"agy\",\"providers\":{
  \"agy\":{\"extension\":\"acp\",\"model\":\"gemini-4-neon\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"sh\",\"-c\",\"exit 0\"],
      \"env\":{\"KEY\":{\"env\":\"ALBEDO_ACP_TEST_KEY\"},\"LEVEL\":\"debug\"},
      \"mode\":\"plan\",\"flavor\":\"antigravity\",
      \"models\":[\"gemini-4-neon\",\"claude-opus-5-5\"],\"fallback\":\"plain\"}},
  \"other\":{\"extension\":\"acp\",\"model\":\"local-default\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"sh\"],\"models\":[\"local-model\"]}},
  \"bare\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\"},
  \"absent\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"albedo-no-such-agent-program\"]}},
  \"unset\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"sh\"],\"env\":{\"KEY\":{\"env\":\"ALBEDO_ACP_TEST_UNSET\"}}}},
  \"lost\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"sh\"],\"fallback\":\"deleted\"}},
  \"looped\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\",
    \"agent\":{\"command\":[\"sh\"],\"fallback\":\"other\"}},
  \"remote\":{\"extension\":\"albedo-proxy\",\"model\":\"plain/gpt\",\"protocol\":\"responses\",
    \"baseUrl\":\"http://127.0.0.1:1\",\"apiKey\":\"fixture-key\"},
  \"plain\":{\"extension\":\"openai\",\"model\":\"gpt\",\"protocol\":\"responses\",
    \"baseUrl\":\"http://127.0.0.1:1/v1\",
    \"agent\":{\"command\":[\"sh\"],\"models\":[\"not-an-agents\"]}}
}}"

/// Its runtime start and store writes can outlast eunit's default limit.
pub fn an_agent_profile_resolves_through_the_runtime_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  fresh_vm.run("'albedo@assembly@composition@tools@acp_test':isolated()", [])
}

/// Runs in the VM `an_agent_profile_resolves_through_the_runtime_test_`
/// starts, whose home holds `config`. Every expectation is checked, and the
/// ones that fail are named together.
pub fn isolated() -> Nil {
  use home <- fresh_vm.with_home()
  let _ = scratch.write(home, "config.json", config)
  albedo_env.set("ALBEDO_ACP_TEST_KEY", "from-the-daemon")
  let acp = albedo_ext_acp.extension()
  let proxy =
    extension.Extension(..albedo_ext_albedo_proxy.extension(), requires: [])
  let assert Ok(host) =
    runtime.start_with_extensions(home <> "/acp.db", [acp, proxy])
  session_fixture.initialise(host)
  let assert Ok(disabled) =
    runtime.start_with_config(
      home <> "/disabled.db",
      extensions.Config([acp], []),
    )
  session_fixture.initialise(disabled)
  let choose = fn(profile, model, effort) {
    session_provider.configured_agent(
      host,
      home,
      info(home, profile, model, effort),
    )
  }
  let effort = fn(choice: Result(Option(session_provider.AgentChoice), String)) {
    result.map(choice, option.then(_, fn(choice) { choice.effort }))
  }
  let assert Ok(sh) = albedo_ports.find_executable("sh")
  let assert Ok(plain) = profiles.named(home, "plain")
  let whole =
    AgentChoice(
      command: ["sh", "-c", "exit 0"],
      proxy: None,
      executable: sh,
      arguments: ["-c", "exit 0"],
      environment: [#("KEY", "from-the-daemon"), #("LEVEL", "debug")],
      mode: Some("plan"),
      flavor: profiles.Antigravity,
      model: "claude-opus-5-5",
      effort: Some(types.XHigh),
      fallback: Some(plain),
    )
  // Every effort, until the agent says which levels its model has
  // (`offers.efforts`).
  let levels = [
    types.NoReasoning,
    types.Minimal,
    types.Low,
    types.Medium,
    types.High,
    types.XHigh,
    types.Max,
  ]
  let assert Ok(enabled) = runtime.global(host)
  let facts = extension.model_info(enabled, "acp", "local-default", None)
  // A caller outside a turn gets an upstream with limits and no stream.
  let assert Ok(upstream) =
    runtime.upstream(
      host,
      "",
      home,
      "agy",
      "acp",
      "gemini-4-neon",
      types.Responses,
      Some("inherit"),
      None,
      False,
      None,
    )
  let streamed =
    upstream.stream(
      albedo_openai.request("gemini-4-neon", [types.User("hello")]),
      fn(_) { types.Continue },
    )

  let media = fn(profile, model) {
    runtime.upstream(
      host,
      "",
      home,
      profile,
      "acp",
      model,
      types.Responses,
      Some("inherit"),
      None,
      False,
      None,
    )
    |> result.map(fn(upstream) { upstream.images.media })
  }

  let id = "acp:antigravity/agy/gemini-4-neon"
  let remote = info(home, "remote", id, None)
  let assert Ok(Some(choice)) = choose("remote", id, None)
  let assert Ok(route) = session_provider.route(host, home, remote, None)
  let expected =
    extension.AgentProxy(
      "runtime/services/albedo_acp_proxy.py",
      dict.from_list([
        #("baseUrl", json.string("http://127.0.0.1:1/v1")),
        #("route", json.null()),
        #("key", json.string("fixture-key")),
      ]),
      "agy",
    )
  let changes_agent = session_provider.changes_agent(host, home, remote, _)
  let other = "acp:antigravity/agy/other"
  let failed =
    [
      #(
        "the session model selects a remote agent on a chat profile",
        choice.proxy == Some(expected)
          && choice.model == "gemini-4-neon"
          && choice.flavor == profiles.Antigravity
          && choice.command == []
          && choose("remote", "plain/gpt", None) == Ok(None),
      ),
      #(
        "a remote agent never falls back to chat",
        case
          route.upstream.stream(albedo_openai.request(id, []), fn(_) {
            types.Continue
          })
        {
          Error(types.Unsupported(_)) -> True
          _ -> False
        },
      ),
      #(
        "a remote switch waits but keeps the same agent's conversation",
        session_provider.waits_for_agent(host, home, remote, "remote", other)
          && !changes_agent(other)
          && changes_agent("acp:antigravity/other/other")
          && changes_agent("plain/gpt"),
      ),
      #(
        "a profile resolves to its whole choice",
        choose("agy", "claude-opus-5-5", Some("xhigh")) == Ok(Some(whole)),
      ),
      #(
        "an effort is kept as asked while the agent has listed no levels",
        effort(choose("agy", "gemini-4-neon", Some("max")))
          == Ok(Some(types.Max)),
      ),
      #(
        "an inherited effort keeps the agent's own level",
        effort(choose("other", "local-model", Some("inherit"))) == Ok(None),
      ),
      #(
        "an ordinary profile is no agent's",
        choose("plain", "gpt", None) == Ok(None),
      ),
      #(
        "a session that disables the extension has no agent",
        session_provider.configured_agent(
          disabled,
          home,
          info(home, "agy", "gemini-4-neon", None),
        )
          == Ok(None),
      ),
      ..list.map(
        ["bare", "absent", "unset", "lost", "looped", "deleted"],
        fn(profile) {
          #(
            "the profile " <> profile <> " is refused",
            result.is_error(choose(profile, "m", None)),
          )
        },
      )
    ]
    |> list.append([
      #(
        "the catalog lists what agent profiles name",
        runtime.model_names(host, "acp", None)
          == ["gemini-4-neon", "claude-opus-5-5", "local-model"],
      ),
      #(
        "any model on an agent profile takes the thought levels",
        session_provider.model_efforts(host, home, "agy", "free-form-id")
          == levels,
      ),
      #(
        "a named model has the levels and no default",
        option.map(facts, fn(info) { #(info.efforts, info.default_effort) })
          == Some(#(levels, None)),
      ),
      #(
        "a model no agent profile names is not this catalog's",
        extension.model_info(enabled, "acp", "not-an-agents", None) == None,
      ),
      #(
        "the upstream keeps image limits",
        upstream.images.max_edge == types.any_images.max_edge,
      ),
      #(
        "a Gemini model Antigravity runs holds Gemini's clips",
        media("agy", "gemini-4-neon") == Ok(types.gemini_clips),
      ),
      #(
        "another model Antigravity runs holds no clips",
        media("agy", "claude-opus-5-5") == Ok([]),
      ),
      #(
        "another agent's model holds no clips",
        media("other", "local-model") == Ok([]),
      ),
      #("the upstream streams nothing", case streamed {
        Error(types.Unsupported(_) as refused) ->
          option.is_some(upstream.explain(refused))
        _ -> False
      }),
    ])
    |> list.filter(fn(check) { !check.1 })
    |> list.map(fn(check) { check.0 })
  runtime.stop(host)
  runtime.stop(disabled)
  assert failed == []
}

fn info(
  home: String,
  profile: String,
  model: String,
  effort: Option(String),
) -> session_info.Info {
  session_info.Info(
    "",
    "fixture",
    home,
    profile,
    model,
    types.Responses,
    session_info.Idle,
    None,
    effort,
    None,
    False,
    None,
    None,
    None,
  )
}
