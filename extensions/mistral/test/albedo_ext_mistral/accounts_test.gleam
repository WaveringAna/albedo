//// A plain Mistral profile, one that names no key, takes a saved key only
//// when the key was saved for its own endpoint. Taking the first saved key
//// instead sends one host's key, and the conversation, to another host.
//// Selection reads the settings files, so each test writes a scratch home.

import albedo_bytes/ids
import albedo_env
import albedo_ext_mistral/accounts
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import gleam/dynamic.{type Dynamic}
import gleam/option

const host_a = "http://127.0.0.1:9/a"

const host_b = "http://127.0.0.1:9/b"

pub fn a_plain_profile_skips_a_key_saved_for_another_endpoint_test() -> Nil {
  use home <- scratch
  assert accounts.select(home, "a", "session-a", key_environment.empty())
    |> is_error
  let assert Ok(account) =
    accounts.select(home, "b", "session-b", key_environment.empty())
  assert key_accounts.key(account) == "b-key"
  assert accounts.endpoint(home, "b", account) == Ok(host_b)
}

pub fn a_key_saved_for_no_endpoint_serves_any_plain_profile_test() -> Nil {
  use home <- scratch
  write(
    home,
    "creds.json",
    "{\"accounts\":{\"mistral\":[{\"_albedo_account_id\":\"any\",\"type\":\"key\",\"apiKey\":\"any-key\",\"label\":\"any\"}]}}",
  )
  let assert Ok(account) =
    accounts.select(home, "a", "session-c", key_environment.empty())
  assert key_accounts.key(account) == "any-key"
  assert accounts.endpoint(home, "a", account) == Ok(host_a)
}

fn is_error(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}

/// A home with plain Mistral profiles `a` and `b` at two hosts and one key
/// saved for `b`'s.
fn scratch(run: fn(String) -> Nil) -> Nil {
  let home = "/tmp/albedo-mistral-accounts-test-" <> ids.random_hex(8)
  let _ = make_dir(home)
  let saved = albedo_env.lookup("MISTRAL_API_KEY")
  albedo_env.unset("MISTRAL_API_KEY")
  write(
    home,
    "config.json",
    "{\"accountsVersion\":2,\"providers\":{"
      <> "\"a\":{\"extension\":\"mistral\",\"baseUrl\":\""
      <> host_a
      <> "\"},\"b\":{\"extension\":\"mistral\",\"baseUrl\":\""
      <> host_b
      <> "\"}}}",
  )
  write(
    home,
    "creds.json",
    "{\"accounts\":{\"mistral\":[{\"_albedo_account_id\":\"b\",\"type\":\"key\",\"apiKey\":\"b-key\",\"endpoint\":\""
      <> host_b
      <> "\",\"label\":\"b\"}]}}",
  )
  run(home)
  case saved {
    option.Some(value) -> albedo_env.set("MISTRAL_API_KEY", value)
    option.None -> Nil
  }
  let _ = del_dir_r(home)
  Nil
}

fn write(home: String, file: String, text: String) -> Nil {
  let _ = write_file(home <> "/" <> file, text)
  Nil
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
