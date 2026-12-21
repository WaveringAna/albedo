import albedo_bytes/ids
import albedo_env
import albedo_ext_nexus/accounts
import albedo_ext_nexus/cli
import albedo_file
import albedo_protect
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import gleam/bit_array
import gleam/option.{type Option, None, Some}
import gleam/result

const key = "fw_fake-key-0123456789"

fn with_cli(body: fn(String) -> a) -> a {
  let previous_home = albedo_env.lookup("HOME")
  let previous_cli = albedo_env.lookup("NEXUS_CLI")
  let home = "/tmp/albedo-nexus-cli-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home <> "/.nexus")
  albedo_env.set("HOME", home)
  albedo_env.set("NEXUS_CLI", home <> "/nexus")
  let assert Ok(Nil) =
    albedo_file.write(
      home <> "/nexus",
      bit_array.from_string(
        "#!/bin/sh\nif [ \"$1\" = \"key\" ] && [ \"$2\" = \"export\" ]; then\n  cat \"$HOME/.nexus/fake-key\"\n  exit 0\nfi\nexit 1\n",
      ),
    )
  let assert Ok(Nil) = albedo_file.change_mode(home <> "/nexus", 0o755)
  write_minted(home, "key_1")
  write_key(home, key)
  albedo_protect.finally(run: fn() { body(home) }, after: fn() {
    restore("HOME", previous_home)
    restore("NEXUS_CLI", previous_cli)
    let _ = albedo_file.delete_tree(home)
  })
}

fn restore(name: String, previous: Option(String)) -> Nil {
  case previous {
    Some(value) -> albedo_env.set(name, value)
    None -> albedo_env.unset(name)
  }
}

fn write_minted(home: String, key_id: String) -> Nil {
  let json =
    "{\"keyId\":\""
    <> key_id
    <> "\",\"userName\":\"accounts/x1/users/x1\",\"displayName\":\"nexus-cli-test\"}"
  let assert Ok(Nil) =
    albedo_file.write(
      home <> "/.nexus/minted-key.json",
      bit_array.from_string(json),
    )
  Nil
}

fn write_key(home: String, value: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write(home <> "/.nexus/fake-key", bit_array.from_string(value))
  Nil
}

pub fn export_key_reads_the_cli_and_account_names_it_test() -> Nil {
  use home <- with_cli
  assert cli.export_key() == Ok(key)
  let assert Some(minted) = cli.minted()
  assert minted.user_name == "accounts/x1/users/x1"
  assert minted.display_name == "nexus-cli-test"
  let profile =
    key_accounts.Profile(home, "nexus", "nexus", key_environment.empty())
  let assert Some(account) = cli.account(profile, cli.endpoint)
  assert key_accounts.key(account) == key
  assert key_accounts.endpoint(account) == cli.endpoint
  assert key_accounts.identity(account) == "cli:accounts/x1/users/x1"
  Nil
}

pub fn a_rotated_key_is_read_again_test() -> Nil {
  use home <- with_cli
  assert cli.export_key() == Ok(key)
  write_key(home, "fw_rotated-key-9876543210")
  write_minted(home, "key_2")
  assert cli.export_key() == Ok("fw_rotated-key-9876543210")
  Nil
}

pub fn a_cli_without_a_key_is_not_an_account_test() -> Nil {
  use home <- with_cli
  write_key(home, "")
  assert cli.export_key_fresh() |> result.is_error
  let profile =
    key_accounts.Profile(home, "nexus", "nexus", key_environment.empty())
  assert cli.account(profile, cli.endpoint) == None
  Nil
}

pub fn a_missing_cli_is_not_an_account_test() -> Nil {
  use home <- with_cli
  albedo_env.set("NEXUS_CLI", home <> "/missing-nexus")
  assert cli.locate() |> result.is_error
  let profile =
    key_accounts.Profile(home, "nexus", "nexus", key_environment.empty())
  assert cli.account(profile, cli.endpoint) == None
  Nil
}

/// The CLI key belongs to the Fireworks endpoint, not to another baseUrl.
pub fn a_profile_on_another_endpoint_gets_no_cli_key_test() -> Nil {
  use home <- with_cli
  let assert Ok(Nil) =
    albedo_file.write(
      home <> "/config.json",
      bit_array.from_string(
        "{\"providers\":{\"main\":{\"extension\":\"nexus\",\"baseUrl\":\"https://other.example/v1\"}}}",
      ),
    )
  let profile =
    key_accounts.Profile(home, "nexus", "main", key_environment.empty())
  assert accounts.select(profile, "session") |> result.is_error
  Nil
}
