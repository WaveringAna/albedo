//// Signing in through the nexus CLI: the flow opens no listener, shows the
//// CLI's authorize url, hands the pasted code to the CLI, and stores the key
//// the CLI wrote. The CLI is a script on a pseudo-terminal, as the real one
//// runs.

import albedo/support/poll
import albedo/support/scratch
import albedo/support/uuid
import albedo_bytes/ids
import albedo_clock
import albedo_env
import albedo_ext_nexus/accounts as nexus_accounts
import albedo_ext_nexus/cli as nexus_cli
import albedo_ext_nexus/login
import albedo_file
import albedo_protect
import albedo_sdk/auth_accounts
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/oauth
import albedo_sdk/oauth_flows
import albedo_web/etag
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const authorize_url = "https://app.fireworks.ai/nexus/cli/authorize?state=fake"

const retry_url = "https://app.fireworks.ai/nexus/cli/authorize?state=fake2"

const initial_key = "fw_initial-key-0000000000"

const fake_key = "fw_fake-key-0123456789"

const rotated_key = "fw_rotated-key-9876543210"

/// A stand-in nexus CLI shaped like the real one: `key export` prints the
/// stored key, and `login` prints an authorize url and a prompt, takes a
/// fresh url and the "new code" prompt after a refused code, and prints a
/// `{code, message}` error object when it fails.
fn fake_cli() -> String {
  "#!/bin/sh\n"
  <> "if [ \"$1\" = \"key\" ] && [ \"$2\" = \"export\" ]; then\n"
  <> "  cat \"$HOME/.nexus/fake-key\"\n"
  // the CLI rotating its key just after an export: once, or on every export
  <> "  if [ -f \"$HOME/.nexus/rotate-once\" ]; then\n"
  <> "    rm \"$HOME/.nexus/rotate-once\"\n"
  <> "    cp \"$HOME/.nexus/next-key\" \"$HOME/.nexus/fake-key\"\n"
  <> "    cp \"$HOME/.nexus/next-minted.json\" \"$HOME/.nexus/minted-key.json\"\n"
  <> "  fi\n"
  <> "  if [ -f \"$HOME/.nexus/rotate-always\" ]; then\n"
  <> "    n=$(( $(cat \"$HOME/.nexus/rotate-always\") + 1 ))\n"
  <> "    printf '%s' \"$n\" > \"$HOME/.nexus/rotate-always\"\n"
  <> "    printf '{\"keyId\":\"key_r%s\",\"userName\":\"accounts/x1/users/x1\"}' \"$n\" > \"$HOME/.nexus/minted-key.json\"\n"
  <> "  fi\n"
  <> "  exit 0\n"
  <> "fi\n"
  <> "if [ \"$1\" = \"login\" ]; then\n"
  <> "  printf '{\"type\":\"authorize_url\",\"url\":\""
  <> authorize_url
  <> "\"}\\n'\n"
  <> "  printf '{\"type\":\"waiting\"}\\n'\n"
  <> "  question='  Paste the code shown in your browser: '\n"
  <> "  tries=0\n"
  <> "  while true; do\n"
  <> "    printf '%s' \"$question\" >&2\n"
  <> "    IFS= read -r code\n"
  <> "    if [ \"$code\" = \"good-code\" ]; then\n"
  <> "      printf '%s' '{\"keyId\":\"key_2\",\"userName\":\"accounts/x1/users/x1\",\"displayName\":\"nexus-cli-test\"}' > \"$HOME/.nexus/minted-key.json\"\n"
  <> "      printf '%s' '"
  <> fake_key
  <> "' > \"$HOME/.nexus/fake-key\"\n"
  <> "      printf '{\"type\":\"exchanging\"}\\n'\n"
  <> "      printf '{\"type\":\"result\",\"ok\":true,\"reused\":false}\\n'\n"
  <> "      exit 0\n"
  <> "    fi\n"
  <> "    if [ \"$code\" = \"fail-code\" ]; then\n"
  <> "      printf '{\"type\":\"result\",\"ok\":false,\"error\":{\"code\":\"server_error\",\"message\":\"Sign-in failed unexpectedly. Try again.\"}}\\n'\n"
  <> "      exit 1\n"
  <> "    fi\n"
  <> "    tries=$((tries+1))\n"
  <> "    if [ \"$tries\" -ge 2 ]; then\n"
  <> "      printf '{\"type\":\"result\",\"ok\":false,\"error\":{\"code\":\"invalid_grant\",\"message\":\"That code was not issued for this terminal.\"}}\\n'\n"
  <> "      exit 1\n"
  <> "    fi\n"
  <> "    printf '{\"type\":\"authorize_url\",\"url\":\""
  <> retry_url
  <> "\"}\\n'\n"
  <> "    question='  Paste the new code (or press Enter to stop): '\n"
  <> "  done\n"
  <> "fi\n"
  <> "exit 1\n"
}

const listed_body =
  "{\"data\":[{\"id\":\"auto\"},{\"id\":\"accounts/fireworks/models/rune\"},{\"id\":\"accounts/fireworks/routers/rune-ultrafast\"}]}"

/// Fireworks' `/models`, listed only to the key the CLI stored.
fn listing(endpoint: String, key: String) -> Result(#(Int, BitArray), String) {
  case endpoint == nexus_cli.endpoint && key == fake_key {
    True -> Ok(#(200, bit_array.from_string(listed_body)))
    False -> Ok(#(401, <<>>))
  }
}

fn unreachable(
  _endpoint: String,
  _key: String,
) -> Result(#(Int, BitArray), String) {
  Error("the endpoint is unreachable")
}

fn service() -> oauth_flows.Service {
  let assert Ok(service) = oauth_flows.start()
  service
}

fn field(flow: String, key: String) -> String {
  let assert Ok(value) =
    json.parse(flow, decode.field(key, decode.string, decode.success))
  value
}

fn settle(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  deadline: Int,
) -> String {
  poll.settle_by(
    deadline,
    20,
    fn() {
      let assert Ok(flow) = oauth_flows.get_identified(flows, home, id, [login])
      flow
    },
    fn(flow) {
      case field(flow, "state") {
        "waiting" | "exchanging" -> False
        _ -> True
      }
    },
  )
}

fn soon() -> Int {
  albedo_clock.monotonic_ms() + 30_000
}

/// The sign-in URL the helper reports, once the CLI has printed it.
fn await_url(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
) -> String {
  poll.settle_by(
    soon(),
    20,
    fn() {
      let assert Ok(flow) = oauth_flows.get_identified(flows, home, id, [login])
      json.parse(
        flow,
        decode.optional_field("url", "", decode.string, decode.success),
      )
    },
    fn(url) {
      case url {
        Ok(url) -> url != ""
        Error(_) -> False
      }
    },
  )
  |> result.unwrap("")
}

fn start(
  flows: oauth_flows.Service,
  home: String,
  login: oauth.Login,
) -> #(String, String) {
  let id = uuid.v7()
  let assert Ok(#(True, flow)) =
    oauth_flows.start_identified(
      flows,
      home,
      id,
      "nexus",
      "nexus",
      Some(login),
      None,
      "{\"provider\":\"nexus\"}",
      oauth_flows.Manual,
      fn() { None },
    )
  #(id, flow)
}

fn submit(
  flows: oauth_flows.Service,
  home: String,
  id: String,
  login: oauth.Login,
  flow: String,
  code: String,
) -> String {
  let assert Ok(_) =
    oauth_flows.input_identified(flows, home, id, etag.strong(flow), code, [
      login,
    ])
  settle(flows, home, id, login, soon())
}

fn restore(name: String, previous: Option(String)) -> Nil {
  case previous {
    Some(value) -> albedo_env.set(name, value)
    None -> albedo_env.unset(name)
  }
}

fn write_file(path: String, text: String) -> Nil {
  let assert Ok(Nil) = albedo_file.write(path, bit_array.from_string(text))
  Nil
}

/// Runs `body` with `HOME` at a fresh directory whose `nexus` CLI is
/// `fake_cli()` and already holds `initial_key`, restoring the environment
/// and removing the directory.
fn with_fake_cli(body: fn(String) -> a) -> a {
  let previous_home = albedo_env.lookup("HOME")
  let previous_cli = albedo_env.lookup("NEXUS_CLI")
  let fake_home = "/tmp/albedo-nexus-signin-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(fake_home <> "/.nexus")
  write_file(fake_home <> "/nexus", fake_cli())
  let assert Ok(Nil) = albedo_file.change_mode(fake_home <> "/nexus", 0o755)
  write_file(fake_home <> "/.nexus/fake-key", initial_key)
  write_file(
    fake_home <> "/.nexus/minted-key.json",
    "{\"keyId\":\"key_1\",\"userName\":\"accounts/x1/users/x1\",\"displayName\":\"nexus-cli-test\"}",
  )
  albedo_env.set("HOME", fake_home)
  albedo_env.set("NEXUS_CLI", fake_home <> "/nexus")
  albedo_protect.finally(run: fn() { body(fake_home) }, after: fn() {
    restore("HOME", previous_home)
    restore("NEXUS_CLI", previous_cli)
    let _ = albedo_file.delete_tree(fake_home)
  })
}

fn profile(home: String) -> key_accounts.Profile {
  key_accounts.Profile(home, "nexus", "main", key_environment.empty())
}

pub fn a_paste_sign_in_hands_the_code_to_the_cli_and_stores_its_key_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = login.login_with(listing)
  let result =
    with_fake_cli(fn(_fake_home) {
      let #(id, flow) = start(flows, home, login)
      assert await_url(flows, home, id, login) == authorize_url
      assert field(flow, "state") == "waiting"
      let complete = submit(flows, home, id, login, flow, "good-code")
      assert field(complete, "state") == "complete"
      let assert [account] = auth_accounts.accounts(home, login)
      assert account.label == "nexus-cli-test"
      assert account.id == "cli:accounts/x1/users/x1"
      let assert [saved] =
        key_accounts.stored(profile(home)) |> result.unwrap([])
      assert key_accounts.key(saved) == fake_key
      assert key_accounts.endpoint(saved) == nexus_cli.endpoint
      assert key_accounts.source(saved) == "cli"
      // signing in again replaces the same account
      let #(again_id, again_flow) = start(flows, home, login)
      let again = submit(flows, home, again_id, login, again_flow, "good-code")
      assert field(again, "state") == "complete"
      assert list.length(auth_accounts.accounts(home, login)) == 1
      Nil
    })
  let _ = result
  scratch.cleanup(root)
}

pub fn a_refused_code_fails_the_sign_in_test() -> Nil {
  let #(root, _, home) = scratch.fixture()
  let flows = service()
  let login = login.login_with(listing)
  let result =
    with_fake_cli(fn(_fake_home) {
      let #(id, flow) = start(flows, home, login)
      assert field(flow, "state") == "waiting"
      submit(flows, home, id, login, flow, "wrong-code")
    })
  assert field(result, "state") == "failed"
  scratch.cleanup(root)
}

/// A profile that was using the CLI's key keeps working after a sign-in,
/// bound or not, and follows the CLI when it rotates the key later.
pub fn a_signed_in_profile_follows_the_clis_rotated_key_test() -> Nil {
  let flows = service()
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    let base =
      "\"extension\":\"nexus\",\"model\":\"accounts/fireworks/models/rune\",\"protocol\":\"responses\",\"baseUrl\":\"https://api.fireworks.ai/inference/v1\""
    let config = fn(extra: String) {
      "{\"active\":\"main\",\"providers\":{\"main\":{" <> base <> extra <> "}}}"
    }
    write_file(home <> "/config.json", config(""))
    let profile = profile(home)
    let assert Ok(before) = nexus_accounts.select(profile, "before")
    assert key_accounts.key(before) == initial_key
    let #(id, flow) = start(flows, home, login)
    let complete = submit(flows, home, id, login, flow, "good-code")
    assert field(complete, "state") == "complete"
    // the profile is left unbound, so the CLI's key still serves it
    let assert Ok(bytes) = albedo_file.read(home <> "/config.json")
    let assert Ok(saved_config) = json.parse_bits(bytes, decode.dynamic)
    assert decode.run(
        saved_config,
        decode.at(
          ["providers", "main", "accountIds"],
          decode.list(decode.dynamic),
        ),
      )
      |> result.is_error
    let assert Ok(unbound) = nexus_accounts.select(profile, "unbound")
    assert key_accounts.key(unbound) == fake_key
    assert key_accounts.identity(unbound) == "cli:accounts/x1/users/x1"
    // a profile bound to the signed-in account uses the CLI's current key
    let assert [public_id] = auth_accounts.saved_account_ids(home)
    write_file(
      home <> "/config.json",
      config(",\"accountId\":\"" <> public_id <> "\""),
    )
    let assert Ok(bound) = nexus_accounts.select(profile, "bound")
    assert key_accounts.key(bound) == fake_key
    assert key_accounts.identity(bound) == "cli:accounts/x1/users/x1"
    // the CLI rotates its key on its own
    write_file(home <> "/.nexus/fake-key", rotated_key)
    write_file(
      home <> "/.nexus/minted-key.json",
      "{\"keyId\":\"key_3\",\"userName\":\"accounts/x1/users/x1\",\"displayName\":\"nexus-cli-test\"}",
    )
    let assert Ok(rotated) = nexus_accounts.select(profile, "rotated")
    assert key_accounts.key(rotated) == rotated_key
  })
}

fn saved_config(home: String) -> Dynamic {
  let assert Ok(bytes) = albedo_file.read(home <> "/config.json")
  let assert Ok(config) = json.parse_bits(bytes, decode.dynamic)
  config
}

fn profile_names(home: String) -> List(String) {
  case albedo_file.read(home <> "/config.json") {
    Error(_) -> []
    Ok(_) ->
      decode.run(
        saved_config(home),
        decode.optional_field(
          "providers",
          [],
          decode.dict(decode.string, decode.dynamic)
            |> decode.map(dict.keys),
          decode.success,
        ),
      )
      |> result.unwrap([])
  }
}

fn saved_text(home: String, path: List(String)) -> String {
  let assert Ok(text) =
    decode.run(saved_config(home), decode.at(path, decode.string))
  text
}

/// No profile uses nexus: the sign-in creates one on the first model the
/// endpoint lists, over the Responses API, rotating through the new account.
/// It saves no baseUrl, so it reads Fireworks' models and the CLI's key.
pub fn a_first_sign_in_creates_a_profile_on_the_listed_model_test() -> Nil {
  let flows = service()
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    let #(id, flow) = start(flows, home, login)
    let complete = submit(flows, home, id, login, flow, "good-code")
    assert field(complete, "state") == "complete"
    let assert [public_id] = auth_accounts.saved_account_ids(home)
    assert profile_names(home) == ["nexus"]
    assert saved_text(home, ["active"]) == "nexus"
    assert saved_text(home, ["providers", "nexus", "extension"]) == "nexus"
    assert saved_text(home, ["providers", "nexus", "model"])
      == "accounts/fireworks/models/rune"
    assert saved_text(home, ["providers", "nexus", "protocol"]) == "responses"
    assert decode.run(
        saved_config(home),
        decode.at(
          ["providers", "nexus", "accountIds"],
          decode.list(decode.string),
        ),
      )
      == Ok([public_id])
    assert nexus_accounts.profile_endpoint(home, "nexus")
      == Ok(nexus_cli.endpoint)
    let nexus =
      key_accounts.Profile(home, "nexus", "nexus", key_environment.empty())
    let assert Ok(selected) = nexus_accounts.select(nexus, "first")
    assert key_accounts.key(selected) == fake_key
    // signing in again keeps the one profile
    let #(again_id, again_flow) = start(flows, home, login)
    let again = submit(flows, home, again_id, login, again_flow, "good-code")
    assert field(again, "state") == "complete"
    assert profile_names(home) == ["nexus"]
  })
}

/// A sign-in whose endpoint lists nothing saves the account alone; signing
/// in again once it lists models creates the missing profile.
pub fn a_saved_account_gets_its_profile_on_the_next_sign_in_test() -> Nil {
  let flows = service()
  with_fake_cli(fn(home) {
    let offline = login.login_with(unreachable)
    let #(id, flow) = start(flows, home, offline)
    let complete = submit(flows, home, id, offline, flow, "good-code")
    assert field(complete, "state") == "complete"
    assert list.length(auth_accounts.saved_account_ids(home)) == 1
    assert profile_names(home) == []
    let online = login.login_with(listing)
    let #(again_id, again_flow) = start(flows, home, online)
    let again = submit(flows, home, again_id, online, again_flow, "good-code")
    assert field(again, "state") == "complete"
    assert list.length(auth_accounts.saved_account_ids(home)) == 1
    assert profile_names(home) == ["nexus"]
    assert saved_text(home, ["providers", "nexus", "model"])
      == "accounts/fireworks/models/rune"
  })
}

/// The CLI's key serves a profile that names no endpoint or Fireworks', and
/// never one that names another endpoint, for requests or for its catalog.
pub fn a_custom_endpoint_never_takes_the_cli_key_test() -> Nil {
  with_fake_cli(fn(home) {
    write_file(
      home <> "/config.json",
      "{\"active\":\"plain\",\"providers\":{\"plain\":{\"extension\":\"nexus\",\"model\":\"m\",\"protocol\":\"responses\",\"baseUrl\":\"\"},\"custom\":{\"extension\":\"nexus\",\"model\":\"m\",\"protocol\":\"responses\",\"baseUrl\":\"https://example.test/v1\"}}}",
    )
    let plain =
      key_accounts.Profile(home, "nexus", "plain", key_environment.empty())
    let assert Ok(selected) = nexus_accounts.select(plain, "plain")
    assert key_accounts.key(selected) == initial_key
    let custom =
      key_accounts.Profile(home, "nexus", "custom", key_environment.empty())
    let assert Error(_) = nexus_accounts.select(custom, "custom")
    assert nexus_accounts.discovery_key(
        home,
        "https://example.test/v1",
        key_environment.empty(),
      )
      == ""
    assert nexus_accounts.discovery_key(
        home,
        nexus_cli.endpoint,
        key_environment.empty(),
      )
      == initial_key
  })
}

/// Signing out of the signed-in account removes it and the profile its first
/// sign-in made, and leaves the CLI's key and other profiles alone. The CLI's
/// key still serves the Fireworks endpoint, and signing in again starts over.
pub fn signing_out_removes_the_saved_account_and_keeps_the_cli_key_test() -> Nil {
  let flows = service()
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    write_file(
      home <> "/config.json",
      "{\"active\":\"other\",\"providers\":{\"other\":{\"extension\":\"openai\",\"model\":\"m\",\"protocol\":\"responses\",\"baseUrl\":\"https://example.test/v1\"}}}",
    )
    let #(id, flow) = start(flows, home, login)
    let complete = submit(flows, home, id, login, flow, "good-code")
    assert field(complete, "state") == "complete"
    assert profile_names(home) |> list.sort(string.compare)
      == ["nexus", "other"]
    let assert [public_id] = auth_accounts.saved_account_ids(home)
    let keys = key_environment.empty()
    let assert Ok(projected) =
      auth_accounts.account_projection(home, [login], keys)
    let assert [account] =
      list.filter(projected, fn(account) {
        dict.get(account, "id") == Ok(dynamic.string(public_id))
      })
    assert dict.get(account, "source") == Ok(dynamic.string("saved"))
    assert dict.get(account, "kind") == Ok(dynamic.string("model"))
    let assert Ok(_) =
      auth_accounts.rename_account(home, [login], public_id, "work", keys)
    assert auth_accounts.accounts(home, login)
      |> list.map(fn(account) { account.label })
      == ["work"]
    let assert Ok(Nil) =
      auth_accounts.remove_account(home, [login], public_id, keys)
    assert auth_accounts.saved_account_ids(home) == []
    assert profile_names(home) == ["other"]
    assert saved_text(home, ["active"]) == "other"
    let assert Ok(cli_key) = albedo_file.read(home <> "/.nexus/fake-key")
    assert cli_key == bit_array.from_string(fake_key)
    assert nexus_accounts.discovery_key(home, nexus_cli.endpoint, keys)
      == fake_key
    let #(again_id, again_flow) = start(flows, home, login)
    let again = submit(flows, home, again_id, login, again_flow, "good-code")
    assert field(again, "state") == "complete"
    assert profile_names(home) |> list.sort(string.compare)
      == ["nexus", "other"]
  })
}

/// A key the environment holds is listed but cannot be renamed or removed.
pub fn an_environment_key_cannot_be_changed_test() -> Nil {
  let variable = "ALBEDO_NEXUS_SIGN_OUT_TEST_KEY"
  let previous = albedo_env.lookup(variable)
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    albedo_env.set(variable, "fw_from-the-environment")
    write_file(
      home <> "/config.json",
      "{\"active\":\"nexus\",\"providers\":{\"nexus\":{\"extension\":\"nexus\",\"model\":\"m\",\"protocol\":\"responses\",\"baseUrl\":\"https://example.test/v1\"}}}",
    )
    let keys = key_environment.new([fn(_home, _endpoint) { [variable] }])
    let id = "env:" <> variable
    let assert Ok(projected) =
      auth_accounts.account_projection(home, [login], keys)
    let assert [account] =
      list.filter(projected, fn(account) {
        dict.get(account, "id") == Ok(dynamic.string(id))
      })
    assert dict.get(account, "source") == Ok(dynamic.string("env"))
    assert decode.run(
        dict.get(account, "expires_at") |> result.unwrap(dynamic.string("")),
        decode.optional(decode.string),
      )
      == Ok(None)
    let assert Error(#(409, "account_external", _)) =
      auth_accounts.rename_account(home, [login], id, "mine", keys)
    let assert Error(#(409, "account_external", _)) =
      auth_accounts.remove_account(home, [login], id, keys)
    assert profile_names(home) == ["nexus"]
  })
  restore(variable, previous)
}

fn minted(home: String, key_id: String, user: String, expires: String) -> Nil {
  write_file(
    home <> "/.nexus/minted-key.json",
    "{\"keyId\":\""
      <> key_id
      <> "\",\"userName\":\""
      <> user
      <> "\",\"displayName\":\"nexus-cli-test\""
      <> expires
      <> "}",
  )
}

fn expiry(home: String, login: oauth.Login, id: String) -> Option(String) {
  let assert Ok(projected) =
    auth_accounts.account_projection(home, [login], key_environment.empty())
  let assert [account] =
    list.filter(projected, fn(account) {
      dict.get(account, "id") == Ok(dynamic.string(id))
    })
  let assert Ok(at) = dict.get(account, "expires_at")
  decode.run(at, decode.optional(decode.string)) |> result.unwrap(None)
}

/// The signed-in key shows when the CLI says its key expires, for the CLI's
/// own user only; a missing or malformed date shows none. After the CLI
/// rotates its key, the expiry and the model list follow the new key.
pub fn a_cli_key_shows_the_expiry_the_cli_recorded_test() -> Nil {
  let flows = service()
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    let #(id, flow) = start(flows, home, login)
    let complete = submit(flows, home, id, login, flow, "good-code")
    assert field(complete, "state") == "complete"
    let assert [public_id] = auth_accounts.saved_account_ids(home)
    let user = "accounts/x1/users/x1"
    minted(home, "key_2", user, ",\"expiresAt\":\"2026-12-28T19:38:01.566Z\"")
    assert expiry(home, login, public_id) == Some("2026-12-28T19:38:01.566Z")
    let assert Ok(snapshot) =
      auth_accounts.auth_snapshot(home, [login], key_environment.empty())
    assert json.parse(
        snapshot,
        decode.at(
          ["accounts"],
          decode.list(decode.at(["expires_at"], decode.optional(decode.string))),
        ),
      )
      == Ok([Some("2026-12-28T19:38:01.566Z")])
    minted(home, "key_2", user, "")
    assert expiry(home, login, public_id) == None
    minted(home, "key_2", user, ",\"expiresAt\":\"next week\"")
    assert expiry(home, login, public_id) == None
    minted(home, "key_2", user, ",\"expiresAt\":1767000000")
    assert expiry(home, login, public_id) == None
    minted(
      home,
      "key_9",
      "accounts/x2/users/x2",
      ",\"expiresAt\":\"2026-12-28T19:38:01.566Z\"",
    )
    assert expiry(home, login, public_id) == None
    // the CLI rotates its key on its own
    write_file(home <> "/.nexus/fake-key", rotated_key)
    minted(home, "key_3", user, ",\"expiresAt\":\"2027-01-04T08:00:00.000Z\"")
    assert expiry(home, login, public_id) == Some("2027-01-04T08:00:00.000Z")
    assert nexus_accounts.discovery_key(
        home,
        nexus_cli.endpoint,
        key_environment.empty(),
      )
      == rotated_key
  })
}

/// A key pasted for the Fireworks endpoint never shows the CLI's expiry,
/// even while the CLI has one.
pub fn a_pasted_key_shows_no_expiry_test() -> Nil {
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    minted(
      home,
      "key_1",
      "accounts/x1/users/x1",
      ",\"expiresAt\":\"2026-12-28T19:38:01.566Z\"",
    )
    let id = "0190a000-0000-7000-8000-00000000000a"
    let assert Ok(_) =
      auth_accounts.put_key(
        home,
        "nexus",
        id,
        nexus_cli.endpoint,
        "fw_pasted-key-0000000000",
        "pasted",
      )
    assert expiry(home, login, id) == None
    let assert Ok(projected) =
      auth_accounts.account_projection(home, [login], key_environment.empty())
    assert list.filter_map(projected, dict.get(_, "kind"))
      == [dynamic.string("key")]
  })
}

/// Once the CLI signs in as another user, the account saved for the first
/// keeps its own key for requests and listing, and shows no expiry. A rename
/// stays whatever the CLI calls its user.
pub fn a_cli_signed_in_as_someone_else_never_lends_its_key_test() -> Nil {
  let flows = service()
  let login = login.login_with(listing)
  with_fake_cli(fn(home) {
    let #(id, flow) = start(flows, home, login)
    let complete = submit(flows, home, id, login, flow, "good-code")
    assert field(complete, "state") == "complete"
    let assert [public_id] = auth_accounts.saved_account_ids(home)
    let keys = key_environment.empty()
    let assert Ok(_) =
      auth_accounts.rename_account(home, [login], public_id, "work", keys)
    write_file(
      home <> "/config.json",
      "{\"active\":\"main\",\"providers\":{\"main\":{\"extension\":\"nexus\",\"model\":\"m\",\"protocol\":\"responses\",\"baseUrl\":\"https://api.fireworks.ai/inference/v1\",\"accountId\":\""
        <> public_id
        <> "\"}}}",
    )
    // the CLI signs in as user B
    write_file(home <> "/.nexus/fake-key", rotated_key)
    minted(
      home,
      "key_7",
      "accounts/x2/users/x2",
      ",\"expiresAt\":\"2026-12-28T19:38:01.566Z\"",
    )
    let assert Ok(bound) = nexus_accounts.select(profile(home), "a-vs-b")
    assert key_accounts.key(bound) == fake_key
    assert nexus_accounts.discovery_key(home, nexus_cli.endpoint, keys)
      == fake_key
    assert expiry(home, login, public_id) == None
    assert auth_accounts.accounts(home, login)
      |> list.map(fn(account) { account.label })
      == ["work"]
    // user A again, with a renewed key: the account follows it
    minted(
      home,
      "key_8",
      "accounts/x1/users/x1",
      ",\"expiresAt\":\"2027-01-04T08:00:00.000Z\"",
    )
    let assert Ok(renewed) = nexus_accounts.select(profile(home), "renewed")
    assert key_accounts.key(renewed) == rotated_key
    assert nexus_accounts.discovery_key(home, nexus_cli.endpoint, keys)
      == rotated_key
    assert expiry(home, login, public_id) == Some("2027-01-04T08:00:00.000Z")
    assert auth_accounts.accounts(home, login)
      |> list.map(fn(account) { account.label })
      == ["work"]
  })
}

/// The CLI rotates its key, to another user, right after printing the old
/// one. The key read then is never paired with the new identity or cached
/// under the new key's id: the read starts over and binds the new key to its
/// own user.
pub fn a_rotation_during_an_export_binds_the_key_to_its_own_user_test() -> Nil {
  with_fake_cli(fn(home) {
    write_file(home <> "/.nexus/next-key", rotated_key)
    write_file(
      home <> "/.nexus/next-minted.json",
      "{\"keyId\":\"key_9\",\"userName\":\"accounts/x2/users/x2\",\"displayName\":\"b\"}",
    )
    write_file(home <> "/.nexus/rotate-once", "")
    let assert Ok(held) = nexus_cli.held()
    assert held.key == rotated_key
    assert held.account.user == "accounts/x2/users/x2"
    let assert Ok(cached) = nexus_cli.export_key()
    assert cached == rotated_key
    let assert option.Some(live) =
      nexus_cli.account(profile(home), nexus_cli.endpoint)
    assert key_accounts.key(live) == rotated_key
    assert key_accounts.identity(live) == "cli:accounts/x2/users/x2"
  })
}

/// A CLI whose key keeps changing under every read yields no key at all.
pub fn a_cli_that_never_settles_lends_no_key_test() -> Nil {
  with_fake_cli(fn(home) {
    write_file(home <> "/.nexus/rotate-always", "0")
    let assert Error(_) = nexus_cli.held_fresh()
    assert nexus_cli.account(profile(home), nexus_cli.endpoint) == None
  })
}

/// Without a key id the CLI's key is never cached, so a key read for one user
/// is never handed out with another user's identity.
pub fn keys_without_an_id_are_never_cached_test() -> Nil {
  with_fake_cli(fn(home) {
    write_file(
      home <> "/.nexus/minted-key.json",
      "{\"userName\":\"accounts/x1/users/x1\"}",
    )
    let assert Ok(first) = nexus_cli.held()
    assert first.key == initial_key
    assert first.account.user == "accounts/x1/users/x1"
    write_file(home <> "/.nexus/fake-key", rotated_key)
    write_file(
      home <> "/.nexus/minted-key.json",
      "{\"keyId\":\"\",\"userName\":\"accounts/x2/users/x2\"}",
    )
    let assert Ok(second) = nexus_cli.held()
    assert second.key == rotated_key
    assert second.account.user == "accounts/x2/users/x2"
  })
}
