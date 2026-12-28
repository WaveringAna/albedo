//// What signing an account out leaves in `config.json` (auth.md "Accounts").
//// The defect: the last sign-in of a service gone from `creds.json`, with its
//// setup still in `config.json` and still the default, so every picker went
//// on offering models no account could serve until the file was edited by
//// hand. The setups that must outlive a sign-out are here too: one whose
//// service has another account, one holding a key of its own, and one of a
//// provider that has no sign-in.

import albedo_sdk/auth_accounts
import albedo_sdk/key_environment
import albedo_sdk/oauth
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

pub fn signing_in_repairs_a_missing_pin_only_for_an_unambiguous_service_test() -> Nil {
  let assert Ok(current) =
    json.parse(
      config("work", [
        #("work", "service", [#("accountId", json.string("lost"))]),
        #("env", "service", [#("accountId", json.string("env:KEY"))]),
        #("other", "another", [#("accountId", json.string("lost"))]),
        #("keyed", "service", [#("accountId", json.string("lost"))]),
      ]),
      decode.dynamic,
    )
  let join = fn(known, accounts) {
    let assert Ok(saved) =
      json.parse(creds(accounts, ["keyed"]), decode.dynamic)
    let assert Ok(next) =
      auth_accounts.joined(
        current,
        known,
        saved,
        "service-store",
        "service",
        "new",
        None,
      )
    next
  }
  let pin = fn(next, name) {
    decode.run(next, decode.at(["providers", name, "accountId"], decode.string))
  }
  let repaired = join(False, [sign_in("new")])
  assert pin(repaired, "work") == Ok("new")
  assert pin(repaired, "env") == Ok("env:KEY")
  assert pin(repaired, "other") == Ok("lost")
  assert pin(repaired, "keyed") == Ok("lost")
  assert join(True, [sign_in("new")]) == repaired
  assert join(False, [sign_in("lost"), sign_in("new")]) == current
}

pub fn the_last_sign_out_of_a_service_removes_its_setups_test() -> Nil {
  use home <- scratch
  write(home, "creds.json", creds([sign_in("one")], []))
  write(
    home,
    "config.json",
    config("service", [
      #("service", "service", [#("accountId", json.string("one"))]),
      #("rotating", "service", [#("accountIds", ids(["one"]))]),
      #("automatic", "service", []),
      #("other", "openai", []),
    ]),
  )
  let assert Ok(Nil) = sign_out(home, "one")
  assert setups(home) == ["other"]
  // The default named a removed setup, so none is set.
  assert default(home) == ""
}

pub fn a_default_on_another_service_stays_test() -> Nil {
  use home <- scratch
  write(home, "creds.json", creds([sign_in("one")], []))
  write(
    home,
    "config.json",
    config("other", [#("service", "service", []), #("other", "openai", [])]),
  )
  let assert Ok(Nil) = sign_out(home, "one")
  assert setups(home) == ["other"]
  assert default(home) == "other"
}

pub fn a_service_with_another_account_keeps_its_setups_test() -> Nil {
  use home <- scratch
  write(home, "creds.json", creds([sign_in("one"), sign_in("two")], []))
  write(
    home,
    "config.json",
    config("service", [
      #("service", "service", [#("accountId", json.string("one"))]),
    ]),
  )
  let assert Ok(Nil) = sign_out(home, "one")
  assert setups(home) == ["service"]
  assert default(home) == "service"
  // The pin went with the account: the setup selects from what is left.
  assert decode.run(
      read(home, "config.json"),
      decode.at(["providers", "service", "accountId"], decode.string),
    )
    |> result.is_error
}

pub fn a_setup_with_its_own_key_outlives_the_last_sign_out_test() -> Nil {
  use home <- scratch
  write(home, "creds.json", creds([sign_in("one")], ["saved"]))
  write(
    home,
    "config.json",
    config("inline", [
      #("inline", "service", [#("apiKey", json.string("key"))]),
      #("saved", "service", []),
      #("bare", "service", []),
    ]),
  )
  let assert Ok(Nil) = sign_out(home, "one")
  assert setups(home) == ["inline", "saved"]
  assert default(home) == "inline"
}

pub fn a_service_whose_account_is_a_key_loses_its_setups_too_test() -> Nil {
  use home <- scratch
  // Mistral's sign-in saves a key, under the store its pasted keys share.
  write(home, "creds.json", key_account("mistral"))
  write(
    home,
    "config.json",
    config("mistral", [
      #("mistral", "mistral", [#("accountId", json.string("one"))]),
    ]),
  )
  let assert Ok(Nil) =
    auth_accounts.remove_account(
      home,
      [login("mistral", "mistral")],
      "one",
      key_environment.empty(),
    )
  assert setups(home) == []
  assert default(home) == ""
}

pub fn a_provider_without_a_sign_in_keeps_its_setups_test() -> Nil {
  use home <- scratch
  // An openai setup names an endpoint the user wrote: it outlives its key.
  write(home, "creds.json", key_account("openai"))
  write(
    home,
    "config.json",
    config("custom", [
      #("custom", "openai", [#("accountId", json.string("one"))]),
    ]),
  )
  let assert Ok(Nil) = sign_out(home, "one")
  assert setups(home) == ["custom"]
  assert default(home) == "custom"
}

// ---- a service with one model sign-in ----------------------------------------

fn sign_out(home: String, id: String) -> Result(Nil, auth_accounts.Failure) {
  auth_accounts.remove_account(
    home,
    [login("service", "service-store")],
    id,
    key_environment.empty(),
  )
}

fn login(provider: String, store: String) -> oauth.Login {
  oauth.Login(
    provider:,
    label: "Service",
    detail: "",
    kind: oauth.Model,
    store:,
    callback: oauth.Callback("127.0.0.1", 0, "/callback", [0]),
    authorize: fn(_) { Error("not in this test") },
    exchange: fn(_, _, _) { Error("not in this test") },
    account: fn(value) {
      let id =
        decode.run(value, decode.at(["user"], decode.string))
        |> result.unwrap("")
      oauth.account(id:, label: id, detail: "", selected: False)
    },
    terms: None,
    issuer: None,
  )
}

fn sign_in(id: String) -> json.Json {
  json.object([
    #("type", json.string("oauth")),
    #("_albedo_account_id", json.string(id)),
    #("user", json.string("user-" <> id)),
    #("access", json.string("access-" <> id)),
  ])
}

fn key_account(store: String) -> String {
  json.object([
    #(
      "accounts",
      json.object([
        #(
          store,
          json.preprocessed_array([
            json.object([
              #("type", json.string("key")),
              #("_albedo_account_id", json.string("one")),
              #("endpoint", json.string("https://service.example/v1")),
              #("apiKey", json.string("key")),
              #("label", json.string("a key")),
            ]),
          ]),
        ),
      ]),
    ),
  ])
  |> json.to_string
}

fn creds(accounts: List(json.Json), keyed: List(String)) -> String {
  json.object([
    #(
      "accounts",
      json.object([#("service-store", json.preprocessed_array(accounts))]),
    ),
    #(
      "providers",
      json.object(
        list.map(keyed, fn(name) {
          #(name, json.object([#("apiKey", json.string("key"))]))
        }),
      ),
    ),
  ])
  |> json.to_string
}

fn ids(values: List(String)) -> json.Json {
  json.array(values, json.string)
}

fn config(
  active: String,
  profiles: List(#(String, String, List(#(String, json.Json)))),
) -> String {
  json.object([
    #("active", json.string(active)),
    #("accountsVersion", json.int(2)),
    #(
      "providers",
      json.object(
        list.map(profiles, fn(profile) {
          let #(name, extension, fields) = profile
          #(
            name,
            json.object([
              #("extension", json.string(extension)),
              #("baseUrl", json.string("")),
              #("model", json.string("a-model")),
              #("protocol", json.string("responses")),
              ..fields
            ]),
          )
        }),
      ),
    ),
  ])
  |> json.to_string
}

fn setups(home: String) -> List(String) {
  decode.run(
    read(home, "config.json"),
    decode.at(["providers"], decode.dict(decode.string, decode.dynamic)),
  )
  |> result.map(dict.keys)
  |> result.unwrap([])
  |> list.sort(string.compare)
}

fn default(home: String) -> String {
  decode.run(read(home, "config.json"), decode.at(["active"], decode.string))
  |> result.unwrap("missing")
}

// ---- homes ------------------------------------------------------------------

fn scratch(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-sign-out-test-"
    <> int.to_string(int.absolute_value(unique_integer()))
  let _ = make_dir(home)
  run(home)
  let _ = del_dir_r(home)
  Nil
}

fn write(home: String, file: String, text: String) -> Nil {
  let _ = write_file(home <> "/" <> file, text)
  Nil
}

fn read(home: String, file: String) -> Dynamic {
  let assert Ok(text) = read_file(home <> "/" <> file)
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
