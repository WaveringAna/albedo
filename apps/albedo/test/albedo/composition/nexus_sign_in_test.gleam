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
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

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
  let login = login.login()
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
  let login = login.login()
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
  let login = login.login()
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
