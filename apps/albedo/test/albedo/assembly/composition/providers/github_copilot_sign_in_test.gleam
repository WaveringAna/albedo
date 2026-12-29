//// Pins credential bytes through the public device-flow callback. The fixture
//// supplies malformed entitlement fields and lookup failure, not private builders.

import albedo/support/scratch
import albedo/support/sdk_peer
import albedo_env
import albedo_ext_github_copilot/accounts
import albedo_protect
import albedo_sdk/key_environment
import albedo_sdk/usage_feed
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

fn credential() -> Result(dict.Dict(String, dynamic.Dynamic), String) {
  accounts.device_flow().credential(
    dict.from_list([#("access_token", dynamic.string("gho_secret"))]),
  )
}

pub fn entitlement_lookup_preserves_credential_bytes_test() -> Nil {
  list.each(
    [
      #(500, "{}", "f49a3f81", "", "GitHub Copilot", ""),
      #(
        200,
        "{\"login\":7,\"endpoints\":{\"api\":\"\"}}",
        "f49a3f81",
        "",
        "GitHub Copilot",
        "",
      ),
      #(
        200,
        "{\"login\":\"octo\",\"endpoints\":{\"api\":\"https://api.example.test//\"}}",
        "octo",
        "octo",
        "octo",
        "https://api.example.test",
      ),
    ],
    fn(case_) {
      use _ <- sdk_peer.with_responses("COPILOT_GITHUB_API", [
        #("/copilot_internal/user", case_.0, case_.1),
      ])
      let assert Ok(saved) = credential()
      let expected = [
        #("type", "oauth"),
        #("access", "gho_secret"),
        #("accountId", case_.2),
        #("login", case_.3),
        #("label", case_.4),
      ]
      let expected = case case_.5 {
        "" -> expected
        endpoint -> [#("endpointsApi", endpoint), ..expected]
      }
      assert saved
        == expected
        |> list.map(fn(pair) { #(pair.0, dynamic.string(pair.1)) })
        |> dict.from_list
    },
  )
}

pub fn explicit_denial_rejects_the_token_test() -> Nil {
  list.each([#("true", "Copilot Free"), #("false", "subscription")], fn(case_) {
    use _ <- sdk_peer.with_responses("COPILOT_GITHUB_API", [
      #(
        "/copilot_internal/user",
        200,
        "{\"chat_enabled\":false,\"can_signup_for_limited\":" <> case_.0 <> "}",
      ),
    ])
    let assert Error(reason) = credential()
    assert string.contains(reason, case_.1)
  })
}

fn quota_field(target: usage_feed.Target, name: String) -> String {
  target.credential
  |> json.to_string
  |> json.parse(decode.at([name], decode.string))
  |> result.unwrap("")
}

pub fn quota_lists_stored_oauth_and_key_accounts_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"github-copilot\":[{\"type\":\"oauth\",\"access\":\"gho_oauth\",\"accountId\":\"id-octo\",\"login\":\"octo\"},{\"type\":\"key\",\"apiKey\":\"ghp_pasted\",\"label\":\"pasted\",\"_albedo_account_id\":\"id-pasted\"}]}}",
    )
  let targets = accounts.quota(home)
  scratch.cleanup(root)
  assert list.map(targets, fn(t) { t.provider })
    == ["github-copilot", "github-copilot"]
  assert list.map(targets, fn(t) { quota_field(t, "access") })
    == ["gho_oauth", "ghp_pasted"]
  assert list.map(targets, fn(t) { quota_field(t, "accountId") })
    == ["id-octo", "id-pasted"]
  assert list.all(targets, fn(t) {
    quota_field(t, "githubApi") == "https://api.github.com"
  })
}

pub fn quota_skips_a_blank_token_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let _ =
    scratch.write(
      home,
      "creds.json",
      "{\"accounts\":{\"github-copilot\":[{\"type\":\"oauth\",\"access\":\"  \",\"login\":\"blank\"},{\"type\":\"oauth\",\"access\":\"gho_real\",\"login\":\"real\"}]}}",
    )
  let targets = accounts.quota(home)
  scratch.cleanup(root)
  assert list.map(targets, fn(t) { quota_field(t, "access") }) == ["gho_real"]
}

pub fn profile_quota_uses_the_environment_key_without_a_stored_account_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  // Environment keys reach candidates through a saved profile that
  // names the variable (env:GITHUB_TOKEN); the runtime catalog naming
  // is the daemon's, not the extension's.
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"providers\":{\"main\":{\"extension\":\"github-copilot\",\"accountIds\":[\"env:GITHUB_TOKEN\"]}}}",
    )
  let keys = key_environment.empty()
  let previous = albedo_env.lookup("GITHUB_TOKEN")
  let result =
    albedo_protect.finally(
      run: fn() {
        albedo_env.set("GITHUB_TOKEN", "gho_env")
        accounts.profile_quota(home, "main", keys)
      },
      after: fn() {
        case previous {
          None -> albedo_env.unset("GITHUB_TOKEN")
          Some(value) -> albedo_env.set("GITHUB_TOKEN", value)
        }
      },
    )
  scratch.cleanup(root)
  let assert Ok(target) = result
  assert target.provider == "github-copilot"
  assert quota_field(target, "access") == "gho_env"
}
