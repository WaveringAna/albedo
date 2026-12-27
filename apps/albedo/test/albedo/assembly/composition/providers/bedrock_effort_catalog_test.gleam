// Hermetic saved-profile and credential-process fixtures cover the boundary
// that a loopback provider cannot exercise under the fixed AWS host policy.

import albedo/runtime
import albedo/runtime/services/core_store
import albedo/session/history/session_provider
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_env
import albedo_ext_bedrock/extension as bedrock
import albedo_ext_bedrock/reasoning
import albedo_file
import albedo_model as types
import albedo_ports/subprocess
import albedo_property
import albedo_protect
import albedo_sdk/extension as harness
import albedo_sdk/key_environment
import albedo_sdk/profiles
import albedo_sdk/store
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn saved_profile_catalog_and_auth_preflight_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  // The fixture sets the AWS profile and helper environment, so it runs in
  // its own VM where parallel suites cannot read or overwrite it.
  fresh_vm.run(
    "'albedo@assembly@composition@providers@bedrock_effort_catalog_test':isolated_fixtures()",
    [],
  )
}

/// Points the AWS environment at a saved profile whose credential process
/// counts its calls and fails, then runs `verify`.
pub fn isolated_fixtures() -> Nil {
  let dir = scratch.directory("albedo-bedrock-effort-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(dir) })
  let calls = albedo_file.join(dir, "calls")
  list.each(
    [
      #("HOME", dir),
      #("ALBEDO_HOME", dir),
      #("AWS_PROFILE", "fixture"),
      #("AWS_CONFIG_FILE", albedo_file.join(dir, "config")),
      #("AWS_SHARED_CREDENTIALS_FILE", albedo_file.join(dir, "credentials")),
      #("AWS_REGION", "us-east-1"),
      #("AWS_DEFAULT_REGION", ""),
      #("AWS_ACCESS_KEY_ID", ""),
      #("AWS_SECRET_ACCESS_KEY", ""),
      #("AWS_SESSION_TOKEN", ""),
      #("AWS_BEARER_TOKEN_BEDROCK", ""),
    ],
    fn(entry) { albedo_env.set(entry.0, entry.1) },
  )
  let assert Ok(python) = subprocess.on_path("python3")
  let helper =
    scratch.write(
      dir,
      "helper.py",
      "import pathlib,sys\npathlib.Path('"
        <> calls
        <> "').open('a').write('called\\n')\nsys.exit(7)\n",
    )
  let _ =
    scratch.write(
      dir,
      "config",
      "[profile fixture]\nregion = us-east-1\ncredential_process = \""
        <> python
        <> "\" \""
        <> helper
        <> "\"\n",
    )
  let _ = scratch.write(dir, "config.json", saved_profiles())
  verify(dir, fn() {
    case albedo_file.read(calls) {
      Error(Nil) -> 0
      Ok(bytes) -> {
        let assert Ok(text) = bit_array.to_string(bytes)
        list.length(string.split(text, "called\n")) - 1
      }
    }
  })
}

fn saved_profiles() -> String {
  let base =
    "\"extension\":\"bedrock\",\"baseUrl\":\"https://bedrock-runtime.us-east-1.amazonaws.com\",\"model\":\"anthropic.claude-opus-4-6-v1\",\"protocol\":\"chat_completions\""
  "{\"active\":\"converse\",\"providers\":{"
  <> "\"converse\":{"
  <> base
  <> ",\"api\":\"converse\"},"
  <> "\"messages\":{"
  <> base
  <> ",\"api\":\"messages\"},"
  <> "\"legacy\":{"
  <> base
  <> "},"
  <> "\"invalid\":{"
  <> base
  <> ",\"api\":\"typo\"},"
  <> "\"other\":{\"extension\":\"openai\",\"model\":\"same\",\"protocol\":\"responses\",\"api\":\"converse\"}}}"
}

pub fn verify(home: String, helper_calls: fn() -> Int) -> Nil {
  let model = "anthropic.claude-opus-4-6-v1"
  let generic = [types.Minimal, types.Low, types.High]
  let catalog =
    harness.Extension(
      "fixture-catalog",
      "disputed model efforts",
      [],
      [
        harness.ModelsPlugin(harness.ModelCatalog(
          fn(id, _) {
            Some(
              harness.ModelInfo(
                ..harness.blank_model(id, "bedrock"),
                context_tokens: Some(123_456),
                efforts: generic,
              ),
            )
          },
          fn(_, _, _) { harness.Local([model, "unknown-model"]) },
          None,
        )),
      ],
      harness.no_initialise,
      tables: [],
      uses: [],
    )
  // Bedrock's profile rules alone, so its provider never answers the catalog.
  let rules =
    harness.Extension(
      "bedrock",
      "Bedrock profile rules",
      [],
      [harness.ProfileModelPlugin(bedrock.profile_model())],
      harness.no_initialise,
      tables: [],
      uses: [],
    )
  let assert Ok(host) =
    runtime.start_with_extensions(home <> "/catalog.db", [catalog, rules])
  assert runtime.profile_effort_override(host, home, "converse", model)
    == Some(reasoning.efforts(model))
  assert session_provider.model_efforts(host, home, "converse", model)
    == [types.Low, types.Medium, types.High, types.Max]
  list.each(
    [
      "unknown-model",
      "anthropic.claude-sonnet-4-5-20250929-v1:0",
      "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/anthropic.claude-opus-4-6-v1",
    ],
    fn(id) {
      assert runtime.profile_effort_override(host, home, "converse", id)
        == Some([])
      assert session_provider.model_efforts(host, home, "converse", id) == []
    },
  )
  list.each(["messages", "legacy", "other", "missing"], fn(profile) {
    assert runtime.profile_effort_override(host, home, profile, model) == None
    assert session_provider.model_efforts(host, home, profile, model) == generic
  })
  assert runtime.profile_effort_override(host, home, "invalid", model)
    == Some([])
  assert session_provider.model_efforts(host, home, "invalid", model) == []
  let assert Some(info) =
    runtime.global(host)
    |> unwrap_extensions
    |> harness.model_info("bedrock", model, None)
  assert info.context_tokens == Some(123_456)
  assert info.efforts == generic
  assert helper_calls() == 0
  runtime.stop(host)

  verify_requests(home, model, helper_calls)
}

fn verify_requests(
  home: String,
  model: String,
  helper_calls: fn() -> Int,
) -> Nil {
  let converse = upstream(home, "converse")
  assert helper_calls() == 0
  let assert Error(types.InvalidRequest(_)) =
    converse.stream(request("", Some(types.High)), fn(_) { types.Continue })
  let assert Error(types.InvalidRequest(_)) =
    converse.stream(
      types.Request(
        ..request(model, Some(types.High)),
        options: types.Options(
          ..types.defaults,
          effort: Some(types.High),
          temperature: Some(0.7),
        ),
      ),
      fn(_) { types.Continue },
    )
  assert helper_calls() == 0
  // Malformed ARN identities have no verified reasoning mapping.
  list.each(
    [
      "arn:aws:bedrock:!::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:US-EAST-1::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:aaaaaaaaaaaaaaaaaaaaa::foundation-model/anthropic.claude-opus-4-6-v1",
      "arn:aws:bedrock:!:123456789012:inference-profile/us.anthropic.claude-opus-4-6-v1",
    ],
    fn(id) {
      let assert Ok(profile) = profiles.named(home, "converse")
      assert bedrock.profile_model().efforts(profile, id) == Some([])
    },
  )
  list.each(
    [
      "anthropic.claude-fable-5",
      "anthropic.claude-fable-5-1",
      "anthropic.claude-mythos-5-1",
    ],
    fn(id) {
      let configured = request(id, Some(types.Low))
      let assert Error(types.InvalidRequest(_)) =
        converse.stream(
          types.Request(
            ..configured,
            options: types.Options(..configured.options, temperature: Some(0.7)),
          ),
          fn(_) { types.Continue },
        )
      assert helper_calls() == 0
    },
  )
  // An effort the model takes, one it maps to the nearest it takes, none, or
  // one for a model without a mapping, which goes without it: each reaches
  // auth, and our helper fails before HTTP.
  list.each(
    [
      #(model, Some(types.Medium)),
      #(model, None),
      #(model, Some(types.XHigh)),
      #("amazon.nova-2-lite-v1:0", Some(types.Max)),
      #("unknown-model", Some(types.High)),
    ],
    fn(pair) {
      let assert Error(types.InvalidRequest(message)) =
        converse.stream(request(pair.0, pair.1), fn(_) { types.Continue })
      assert string.contains(message, "Bedrock credentials missing")
    },
  )
  assert helper_calls() == 5
  // Messages keeps the legacy auth-first order for an invalid body/model.
  let assert Error(types.InvalidRequest(message)) =
    upstream(home, "messages").stream(
      request("not-claude", Some(types.Max)),
      fn(_) { types.Continue },
    )
  assert string.contains(message, "Bedrock credentials missing")
  assert helper_calls() == 6
  Nil
}

fn unwrap_extensions(
  outcome: Result(List(harness.Extension), String),
) -> List(harness.Extension) {
  let assert Ok(extensions) = outcome
  extensions
}

fn upstream(home: String, profile: String) -> harness.Upstream {
  let assert Ok(provider) =
    list.find_map(bedrock.extension().plugins, fn(plugin) {
      case plugin {
        harness.ModelProviderPlugin(provider) -> Ok(provider)
        _ -> Error(Nil)
      }
    })
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Some(resolve) = provider.resolve
  let assert Some(Ok(upstream)) =
    resolve(harness.ModelContext(
      home,
      "fixture-session",
      profile,
      "bedrock",
      "anthropic.claude-opus-4-6-v1",
      types.ChatCompletions,
      None,
      None,
      False,
      None,
      key_environment.empty(),
      harness.unscoped(ledger),
    ))
  assert store.close(ledger) == Ok(Nil)
  upstream
}

fn request(model: String, effort: Option(types.Effort)) -> types.Request {
  types.Request(
    model,
    None,
    [types.User("hello")],
    [],
    Some(100),
    types.Options(..types.defaults, effort: effort),
  )
}
