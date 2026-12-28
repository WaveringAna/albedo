//// OpenAI-compatible account selection: custom endpoints without bound
//// accounts, inline keys, or matching environment variables fall back to an
//// anonymous connection, while canonical OpenAI hosts and explicit bindings
//// keep requiring credentials.

import albedo_bytes/ids
import albedo_env
import albedo_ext_openai/accounts
import albedo_ext_openai/extension as openai
import albedo_file
import albedo_model as types
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import gleam/bit_array
import gleam/json

const lavaridge_url = "http://lavaridge.narwhal-snapper.ts.net:13305/api/v1"

pub fn only_a_zai_coding_plan_profile_supplies_a_quota_key_test() -> Nil {
  use home <- with_home
  let profile = fn(url) {
    json.object([
      #("extension", json.string("openai")),
      #("baseUrl", json.string(url)),
      #("apiKey", json.string("fake-key")),
      #("model", json.string("glm")),
      #("protocol", json.string("chat_completions")),
    ])
  }
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #("coding", profile("https://api.z.ai/api/coding/paas/v4/")),
          #("standard", profile("https://api.z.ai/api/paas/v4")),
        ]),
      ),
    ]),
  )
  let assert [#("openai", source)] =
    extension.quota_sources([openai.extension()])
  let keys = key_environment.empty()
  let assert Ok(target) = source.profile(home, "coding", keys)
  assert #(target.provider, target.label) == #("zai", "coding")
  assert source.profile(home, "standard", keys) == Error(Nil)
}

pub fn custom_endpoint_without_credentials_selects_anonymous_account_test() -> Nil {
  use home <- with_home
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #(
            "lavaridge",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("model", json.string("Qwen4-35B-A3B-Gufo")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "cleared",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("http://127.0.0.1:8000/v1")),
              #("accountId", json.null()),
              #("accountIds", json.null()),
              #("model", json.string("local-model")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
        ]),
      ),
    ]),
  )

  let lavaridge =
    key_accounts.Profile(home, "openai", "lavaridge", key_environment.empty())
  let assert Ok(account) = accounts.select(lavaridge, "sess-1")
  assert key_accounts.endpoint(account) == lavaridge_url
  assert key_accounts.key(account) == ""
  // Anonymous accounts are never persisted or marked in creds.json.
  assert key_accounts.mark_limited(account, types.Brief)
    == Error("Account is unavailable or changed")
  assert !albedo_file.is_file(albedo_file.join(home, "creds.json"))

  // Explicit null accountId/accountIds (e.g. clearing an old pin) still work.
  let cleared =
    key_accounts.Profile(home, "openai", "cleared", key_environment.empty())
  let assert Ok(cleared_account) = accounts.select(cleared, "sess-2")
  assert key_accounts.endpoint(cleared_account) == "http://127.0.0.1:8000/v1"
  assert key_accounts.key(cleared_account) == ""
}

pub fn canonical_openai_hosts_still_require_a_key_test() -> Nil {
  use home <- with_home
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #(
            "openai",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("https://api.openai.com/v1")),
              #("model", json.string("gpt-5")),
              #("protocol", json.string("responses")),
            ]),
          ),
          #(
            "upper",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("https://API.OPENAI.COM/v1")),
              #("model", json.string("gpt-5")),
              #("protocol", json.string("responses")),
            ]),
          ),
          #(
            "chatgpt",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("https://chatgpt.com/backend-api")),
              #("model", json.string("gpt-5")),
              #("protocol", json.string("responses")),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "openai", key_environment.empty()),
      "sess-1",
    )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "upper", key_environment.empty()),
      "sess-1",
    )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "chatgpt", key_environment.empty()),
      "sess-1",
    )
  Nil
}

pub fn explicit_bindings_and_keys_never_fall_back_to_anonymous_test() -> Nil {
  use home <- with_home
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #(
            "missing-pin",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("accountId", json.string("gone")),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "needs-signin-rotation",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("accountIds", json.array(["one"], json.string)),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "inline",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("apiKey", json.string("sk-inline")),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "pinned",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("accountId", json.string("two")),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "unbound",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
        ]),
      ),
    ]),
  )
  write_creds(
    home,
    json.object([
      #(
        "accounts",
        json.object([
          #(
            "openai",
            json.preprocessed_array([
              json.object([
                #("type", json.string("key")),
                #("_albedo_account_id", json.string("one")),
                #("apiKey", json.string("sk-one")),
                #("endpoint", json.string(lavaridge_url)),
                #("needsSignIn", json.bool(True)),
              ]),
              json.object([
                #("type", json.string("key")),
                #("_albedo_account_id", json.string("two")),
                #("apiKey", json.string("sk-two")),
                #("endpoint", json.string(lavaridge_url)),
                #("label", json.string("saved")),
              ]),
            ]),
          ),
        ]),
      ),
    ]),
  )

  let profile = fn(name) {
    key_accounts.Profile(home, "openai", name, key_environment.empty())
  }
  let assert Error("Profile's selected account is unavailable; run /login") =
    accounts.select(profile("missing-pin"), "sess-1")
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(profile("needs-signin-rotation"), "sess-1")

  let assert Ok(inline) = accounts.select(profile("inline"), "sess-1")
  assert key_accounts.key(inline) == "sk-inline"
  let assert Ok(pinned) = accounts.select(profile("pinned"), "sess-1")
  assert key_accounts.key(pinned) == "sk-two"

  // An unbound profile never steals sibling saved keys; it stays anonymous.
  let assert Ok(unbound) = accounts.select(profile("unbound"), "sess-1")
  assert key_accounts.key(unbound) == ""
  assert key_accounts.endpoint(unbound) == lavaridge_url
}

pub fn matching_environment_key_wins_over_anonymous_test() -> Nil {
  use home <- with_home
  let variable = "ALBEDO_TEST_KEYLESS_ENV_" <> ids.random_hex(6)
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #(
            "custom",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string(lavaridge_url)),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let keys = key_environment.new([fn(_, _) { [variable] }])
  let profile = key_accounts.Profile(home, "openai", "custom", keys)

  // Unset env var falls back to anonymous.
  let assert Ok(anonymous) = accounts.select(profile, "sess-1")
  assert key_accounts.key(anonymous) == ""

  // Setting the env var uses that key instead.
  albedo_env.set(variable, "sk-from-env")
  use <- albedo_protect.finally(after: fn() { albedo_env.unset(variable) })
  let assert Ok(env_account) = accounts.select(profile, "sess-2")
  assert key_accounts.key(env_account) == "sk-from-env"
}

pub fn missing_or_invalid_endpoint_is_refused_test() -> Nil {
  use home <- with_home
  write_config(
    home,
    json.object([
      #(
        "providers",
        json.object([
          #(
            "blank",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("")),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
          #(
            "query",
            json.object([
              #("extension", json.string("openai")),
              #("baseUrl", json.string("http://127.0.0.1:8000/v1?x=1")),
              #("model", json.string("m")),
              #("protocol", json.string("chat_completions")),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "blank", key_environment.empty()),
      "sess-1",
    )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "query", key_environment.empty()),
      "sess-1",
    )
  let assert Error("No API key for this profile; add a key in /login") =
    accounts.select(
      key_accounts.Profile(home, "openai", "missing", key_environment.empty()),
      "sess-1",
    )
  Nil
}

fn write_config(home: String, value: json.Json) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "config.json"),
      bit_array.from_string(json.to_string(value)),
    )
  Nil
}

fn write_creds(home: String, value: json.Json) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(
      albedo_file.join(home, "creds.json"),
      bit_array.from_string(json.to_string(value)),
    )
  Nil
}

fn with_home(body: fn(String) -> a) -> a {
  let home = "/tmp/albedo-openai-accounts-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  albedo_protect.finally(run: fn() { body(home) }, after: fn() {
    let _ = albedo_file.delete_tree(home)
    Nil
  })
}
