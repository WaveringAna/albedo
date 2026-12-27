//// Startup's credential and account migration over homes written before
//// accounts existed. The defects: a secret lost or duplicated, a profile
//// bound to keys saved for another endpoint (each turn then goes to the wrong
//// host), a deliberate plain profile widened again on a later start, an
//// unreadable store overwritten, and a second start that changes what the
//// first wrote. `credentials.migrate` is the whole startup transform, file in
//// and file out, so no daemon is needed.
////
//// The homes under `test/fixtures/accounts-v1/` hold the documents the old
//// end-to-end tests wrote. Keep them as they are while startup still reads
//// that shape.

import albedo_bytes/ids
import albedo_env
import albedo_property
import albedo_sdk/credentials
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

const fixtures = "test/fixtures/accounts-v1/"

const fixture_url = "http://127.0.0.1:9/v1"

const environment = [
  "ALIBABA_API_KEY", "DASHSCOPE_API_KEY", "OPENCODE_GO_API_KEY",
  "OPENCODE_API_KEY",
]

// ---- committed old homes ----------------------------------------------------

pub fn old_pools_become_explicit_and_keys_are_deduplicated_test() -> Nil {
  use home <- fixture("pools")
  let assert Ok(_) = credentials.migrate(home, "test")
  let config = read(home, "config.json")
  let creds = read(home, "creds.json")
  let profile = fn(name) { at(config, ["providers", name]) }
  assert at(config, ["accountsVersion"]) == dyn(2)

  // Rotation profiles reach the old pool, explicitly; pins stay.
  let codex = ids(values(creds, "openai-codex"))
  assert list.length(codex) == 2
  assert field(profile("codex"), "accountIds") == Ok(dyn(codex))
  assert field(profile("pinned"), "accountId") == Ok(dyn("codex-two"))
  assert field(profile("explicit"), "accountIds") == Ok(dyn(["codex-two"]))
  assert field(profile("claude"), "accountId")
    == Ok(first_id(values(creds, "anthropic")))
  assert field(profile("empty"), "accountId") == Error(Nil)
  assert field(profile("empty"), "accountIds") == Error(Nil)

  // Two profiles with one key share one account; the key leaves both.
  let assert [key] = values(creds, "openai")
  assert field(key, "apiKey") == Ok(dyn("same-key"))
  assert field(key, "label") == Ok(dyn("fixture"))
  list.each(["fixture", "same"], fn(name) {
    assert field(profile(name), "accountId") == field(key, "_albedo_account_id")
    assert field(profile(name), "apiKey") == Error(Nil)
    assert field(at(creds, ["providers"]), name) == Error(Nil)
  })

  // OpenCode Go keeps its own key first, then the rest of the old pool.
  let go = values(creds, "opencode-go")
  let go_ids = ids(go)
  assert list.length(go_ids) == 4
  list.each(["go-a", "go-b"], fn(name) {
    let assert Ok(own) =
      list.find(go, fn(value) { field(value, "apiKey") == Ok(dyn(name)) })
    let own = text(own, "_albedo_account_id")
    assert field(profile(name), "accountIds")
      == Ok(dyn([own, ..list.filter(go_ids, fn(id) { id != own })]))
  })
  assert field(profile("go-oauth"), "accountIds") == Ok(dyn(go_ids))
  let assert Ok(legacy) =
    list.find(go, fn(value) { field(value, "apiKey") == Ok(dyn("legacy-go")) })
  assert field(legacy, "limitedUntil") == Ok(dyn(123))
  Nil
}

pub fn alibaba_profiles_keep_the_old_pool_at_their_own_endpoint_test() -> Nil {
  use home <- fixture("alibaba")
  use <- with_env("ALIBABA_API_KEY", "environment-only-secret")
  let assert Ok(_) = credentials.migrate(home, "test")
  let config = read(home, "config.json")
  let creds = read(home, "creds.json")
  assert field(at(creds, ["accounts"]), "alibaba") == Error(Nil)
  assert !string.contains(raw(home, "creds.json"), "environment-only-secret")
  let keys =
    values(creds, "openai")
    |> list.map(fn(value) { #(text(value, "apiKey"), value) })
    |> dict.from_list
  assert dict.keys(keys) |> list.sort(string.compare)
    == ["ali-a", "ali-b", "fixture-key", "legacy-ali"]
  let assert Ok(legacy) = dict.get(keys, "legacy-ali")
  assert field(legacy, "endpoint") == Ok(dyn(fixture_url <> "/legacy"))
  assert field(legacy, "limitedUntil") == Ok(dyn(456))
  // The legacy key's endpoint is neither profile's, so it joins no rotation.
  list.each(["ali-a", "ali-b"], fn(name) {
    let profile = at(config, ["providers", name])
    let assert Ok(own) = dict.get(keys, name)
    assert field(profile, "extension") == Ok(dyn("openai"))
    assert field(profile, "protocol") == Ok(dyn("chat_completions"))
    assert field(profile, "accountIds")
      == Ok(dyn([text(own, "_albedo_account_id"), "env:ALIBABA_API_KEY"]))
    assert field(at(creds, ["providers"]), name) == Error(Nil)
  })
  let assert Ok(ali_a) = dict.get(keys, "ali-a")
  assert field(at(config, ["providers", "ali-a"]), "baseUrl")
    == field(ali_a, "endpoint")
  assert field(ali_a, "endpoint")
    == Ok(dyn(
      "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1",
    ))
}

pub fn an_environment_only_alibaba_profile_keeps_its_endpoint_test() -> Nil {
  use home <- fixture("alibaba-environment")
  use <- with_env("ALIBABA_API_KEY", "environment-only-secret")
  let assert Ok(_) = credentials.migrate(home, "test")
  let profile = at(read(home, "config.json"), ["providers", "ali"])
  assert field(profile, "accountId") == Ok(dyn("env:ALIBABA_API_KEY"))
  assert field(profile, "baseUrl") == Ok(dyn(fixture_url))
  assert !string.contains(raw(home, "creds.json"), "environment-only-secret")
}

pub fn hand_written_key_profiles_keep_their_own_endpoint_and_key_test() -> Nil {
  // Startup once folded every OpenCode Go and Alibaba key into each such
  // profile's rotation, sending its turns to another profile's host.
  use home <- fixture("key-endpoints")
  let assert Ok(_) = credentials.migrate(home, "test")
  let config = read(home, "config.json")
  let creds = read(home, "creds.json")
  list.each(["anthropic-api", "opencode-go", "alibaba"], fn(extension) {
    let store = case extension {
      "alibaba" -> "openai"
      _ -> extension
    }
    list.each(["a", "b"], fn(name) {
      let profile = at(config, ["providers", extension <> "-" <> name])
      let assert Ok(id) = field(profile, "accountId")
        as { extension <> " profile " <> name <> " is bound to one account" }
      assert field(profile, "accountIds") == Error(Nil)
      let assert Ok(account) =
        list.find(values(creds, store), fn(value) {
          field(value, "_albedo_account_id") == Ok(id)
        })
      assert field(account, "apiKey") == Ok(dyn(name <> "-key"))
      assert field(account, "endpoint")
        == Ok(dyn("http://127.0.0.1:9/" <> name))
    })
  })
}

pub fn a_plain_profile_written_after_migration_stays_plain_test() -> Nil {
  use home <- fixture("codex-pool")
  let assert Ok(_) = credentials.migrate(home, "test")
  let creds = raw(home, "creds.json")
  add_profile(
    home,
    "plain",
    json.object([#("extension", json.string("codex"))]),
  )
  let assert Ok(_) = credentials.migrate(home, "test")
  let assert Ok(_) = credentials.migrate(home, "test")
  assert at(read(home, "config.json"), ["providers", "plain"])
    == dyn(dict.from_list([#("extension", "codex")]))
  assert raw(home, "creds.json") == creds
}

pub fn a_hand_written_key_replaces_a_pin_or_rotation_test() -> Nil {
  list.each(["accountId", "accountIds"], fn(binding) {
    use home <- scratch
    let bound = case binding {
      "accountId" -> json.string("old-id")
      _ -> json.array(["old-id"], json.string)
    }
    write(
      home,
      "config.json",
      json.object([
        #("accountsVersion", json.int(2)),
        #(
          "providers",
          json.object([
            #(
              "fixture",
              json.object([
                #("extension", json.string("openai")),
                #("baseUrl", json.string(fixture_url)),
                #(binding, bound),
                #("apiKey", json.string(binding <> "-secret")),
              ]),
            ),
          ]),
        ),
      ]),
    )
    let assert Ok(_) = credentials.migrate(home, "test")
    let profile = at(read(home, "config.json"), ["providers", "fixture"])
    assert field(profile, "accountIds") == Error(Nil)
    assert field(profile, "apiKey") == Error(Nil)
    let assert Ok(id) = field(profile, "accountId")
    let assert [key] = values(read(home, "creds.json"), "openai")
    assert field(key, "_albedo_account_id") == Ok(id)
    assert field(key, "apiKey") == Ok(dyn(binding <> "-secret"))
  })
}

pub fn unreadable_credentials_are_not_replaced_or_marked_migrated_test() -> Nil {
  use home <- fixture("codex-pool")
  write_raw(home, "creds.json", "not json")
  let config = raw(home, "config.json")
  let assert Error(_) = credentials.migrate(home, "test")
  assert raw(home, "creds.json") == "not json"
  assert raw(home, "config.json") == config
}

// ---- generated old homes ----------------------------------------------------

type Home {
  Home(
    version: Option(Int),
    profiles: List(#(String, Profile)),
    accounts: List(#(String, List(Account))),
    secrets: List(#(String, String)),
  )
}

type Profile {
  Profile(
    extension: Option(String),
    base_url: Option(String),
    key: Option(String),
    binding: Binding,
  )
}

type Binding {
  Plain
  Pin(String)
  Rotation(List(String))
  Null
}

/// One saved account. `field` names where an old version kept its secret.
/// An account with an id has `<store>-<n>`, its place in its list, so ids are
/// unique and pins can name them.
type Account {
  Account(id: Bool, field: String, secret: String, at: Option(String))
}

/// Startup turns any old home into one a second start leaves byte for byte,
/// keeps every secret the home held, binds each profile only to keys saved
/// for its own endpoint, and leaves a plain profile added later plain.
pub fn migrating_any_old_home_is_stable_and_loses_no_secret_test_() -> albedo_property.Timed {
  albedo_property.within(3600, migrating_any_old_home)
}

fn migrating_any_old_home() -> Nil {
  use home_value <- albedo_property.run(150, home())
  use home <- scratch
  write(home, "config.json", config_json(home_value))
  write(home, "creds.json", creds_json(home_value))
  let expected = secrets(home_value)
  let assert Ok(_) = credentials.migrate(home, "test")
  let config_text = raw(home, "config.json")
  let creds_text = raw(home, "creds.json")
  let assert Ok(_) = credentials.migrate(home, "test")
  assert raw(home, "config.json") == config_text
  assert raw(home, "creds.json") == creds_text

  let config = read(home, "config.json")
  let creds = read(home, "creds.json")
  assert at(config, ["accountsVersion"]) == dyn(2)
  let kept = set.union(strings(config), strings(creds))
  assert set.difference(expected, kept) |> set.is_empty
    as "a secret the old home held is gone"

  list.each(home_value.profiles, fn(entry) {
    let #(name, original) = entry
    case original.binding {
      Plain | Null -> own_endpoint(config, creds, name)
      Pin(_) | Rotation(_) -> Nil
    }
  })

  list.each(["codex", "claude", "antigravity", "opencode-go"], fn(extension) {
    add_profile(
      home,
      "later",
      json.object([#("extension", json.string(extension))]),
    )
    let assert Ok(_) = credentials.migrate(home, "test")
    assert at(read(home, "config.json"), ["providers", "later"])
      == dyn(dict.from_list([#("extension", extension)]))
    assert raw(home, "creds.json") == creds_text
  })
}

/// Every key account a migrated profile names is saved for that profile's
/// base URL, or for none.
fn own_endpoint(config: Dynamic, creds: Dynamic, name: String) -> Nil {
  let profile = at(config, ["providers", name])
  let base = case field(profile, "baseUrl") {
    Ok(url) -> decode.run(url, decode.string) |> result.unwrap("")
    Error(Nil) -> ""
  }
  let store = case field(profile, "extension") {
    Ok(extension) -> decode.run(extension, decode.string) |> result.unwrap("")
    Error(Nil) -> "openai"
  }
  case base, list.contains(["openai", "opencode-go", "anthropic-api"], store) {
    "", _ | _, False -> Nil
    _, True -> {
      let bound =
        list.append(
          field(profile, "accountId")
            |> result.try(fn(id) {
              decode.run(id, decode.string) |> result.replace_error(Nil)
            })
            |> result.map(list.wrap)
            |> result.unwrap([]),
          field(profile, "accountIds")
            |> result.try(fn(ids) {
              decode.run(ids, decode.list(decode.string))
              |> result.replace_error(Nil)
            })
            |> result.unwrap([]),
        )
      list.each(values(creds, store), fn(account) {
        case list.contains(bound, text(account, "_albedo_account_id")) {
          False -> Nil
          True -> {
            let endpoint = trimmed(text(account, "endpoint"))
            assert endpoint == "" || endpoint == trimmed(base)
              as { name <> " is bound to a key saved for " <> endpoint }
          }
        }
      })
    }
  }
}

fn trimmed(url: String) -> String {
  case string.ends_with(url, "/") {
    True -> trimmed(string.drop_end(url, 1))
    False -> url
  }
}

/// The secrets an old home holds: each profile's own nonempty key, or else the
/// one creds.json keeps for it, and every saved account's.
fn secrets(home: Home) -> Set(String) {
  let shadowed = dict.from_list(home.secrets)
  let profiles =
    list.filter_map(home.profiles, fn(entry) {
      case { entry.1 }.key {
        Some(key) if key != "" -> Ok(key)
        _ -> dict.get(shadowed, entry.0)
      }
    })
  let names = list.map(home.profiles, fn(entry) { entry.0 })
  let orphans =
    list.filter_map(home.secrets, fn(entry) {
      case list.contains(names, entry.0) {
        True -> Error(Nil)
        False -> Ok(entry.1)
      }
    })
  let accounts =
    list.flat_map(home.accounts, fn(entry) {
      list.map(entry.1, fn(account) { account.secret })
    })
  set.from_list(list.flatten([profiles, orphans, accounts]))
  |> set.delete("")
}

fn home() -> Generator(Home) {
  qcheck.map4(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(1)),
      qcheck.return(Some(2)),
    ]),
    qcheck.generic_list(
      qcheck.tuple2(one_of(["p1", "p2", "p3", "p4"]), profile()),
      qcheck.bounded_int(0, 5),
    ),
    qcheck.generic_list(
      qcheck.tuple2(
        one_of(["openai-codex", "opencode-go", "alibaba", "openai", "anthropic"]),
        qcheck.generic_list(account(), qcheck.bounded_int(0, 3)),
      ),
      qcheck.bounded_int(0, 3),
    ),
    qcheck.generic_list(
      qcheck.tuple2(one_of(["p1", "p2", "p5"]), secret()),
      qcheck.bounded_int(0, 2),
    ),
    fn(version, profiles, accounts, secrets) {
      Home(
        version:,
        profiles: dedupe(profiles),
        accounts: dedupe(accounts),
        secrets: dedupe(secrets),
      )
    },
  )
}

fn profile() -> Generator(Profile) {
  qcheck.map4(
    qcheck.option_from(
      one_of([
        "openai", "opencode-go", "anthropic-api", "alibaba", "codex", "claude",
        "antigravity",
      ]),
    ),
    qcheck.option_from(one_of(["", "http://h/a", "http://h/b", "http://h/a/"])),
    qcheck.option_from(qcheck.from_generators(qcheck.return(""), [secret()])),
    qcheck.from_generators(qcheck.return(Plain), [
      qcheck.return(Null),
      qcheck.map(pinned(), Pin),
      qcheck.map(pinned(), fn(id) { Rotation([id]) }),
    ]),
    Profile,
  )
}

fn account() -> Generator(Account) {
  qcheck.map4(
    qcheck.bool(),
    one_of(["apiKey", "key", "access"]),
    secret(),
    qcheck.option_from(one_of(["http://h/a", "http://h/b"])),
    Account,
  )
}

fn pinned() -> Generator(String) {
  one_of(["openai-codex-1", "opencode-go-1", "openai-2"])
}

/// A few secrets, so profiles and accounts share keys.
fn secret() -> Generator(String) {
  one_of(["k1", "k2", "k3"])
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

/// A JSON object keeps the last of each name.
fn dedupe(entries: List(#(String, a))) -> List(#(String, a)) {
  list.fold(entries, [], fn(kept: List(#(String, a)), entry: #(String, a)) {
    [entry, ..list.filter(kept, fn(other: #(String, a)) { other.0 != entry.0 })]
  })
  |> list.reverse
}

fn config_json(home: Home) -> Json {
  let profiles =
    list.map(home.profiles, fn(entry) {
      let #(name, profile) = entry
      let fields =
        list.flatten([
          option.map(profile.extension, fn(value) {
            #("extension", json.string(value))
          })
            |> option.to_result(Nil)
            |> result.map(list.wrap)
            |> result.unwrap([]),
          option.map(profile.base_url, fn(value) {
            #("baseUrl", json.string(value))
          })
            |> option.to_result(Nil)
            |> result.map(list.wrap)
            |> result.unwrap([]),
          option.map(profile.key, fn(value) { #("apiKey", json.string(value)) })
            |> option.to_result(Nil)
            |> result.map(list.wrap)
            |> result.unwrap([]),
          case profile.binding {
            Plain -> []
            Null -> [#("accountIds", json.null())]
            Pin(id) -> [#("accountId", json.string(id))]
            Rotation(ids) -> [#("accountIds", json.array(ids, json.string))]
          },
        ])
      #(name, json.object(fields))
    })
  json.object(
    list.flatten([
      [#("providers", json.object(profiles))],
      case home.version {
        Some(version) -> [#("accountsVersion", json.int(version))]
        None -> []
      },
    ]),
  )
}

fn creds_json(home: Home) -> Json {
  let accounts =
    list.map(home.accounts, fn(entry) {
      #(
        entry.0,
        json.preprocessed_array(
          list.index_map(entry.1, fn(account, index) {
            json.object(
              list.flatten([
                [#(account.field, json.string(account.secret))],
                case account.field {
                  "access" -> [#("type", json.string("oauth"))]
                  _ -> []
                },
                case account.id {
                  True -> [
                    #(
                      "_albedo_account_id",
                      json.string(entry.0 <> "-" <> int.to_string(index + 1)),
                    ),
                  ]
                  False -> []
                },
                case account.at {
                  Some(url) -> [#("endpoint", json.string(url))]
                  None -> []
                },
              ]),
            )
          }),
        ),
      )
    })
  json.object([
    #("accounts", json.object(accounts)),
    #(
      "providers",
      json.object(
        list.map(home.secrets, fn(entry) {
          #(entry.0, json.object([#("apiKey", json.string(entry.1))]))
        }),
      ),
    ),
  ])
}

// ---- documents --------------------------------------------------------------

fn read(home: String, file: String) -> Dynamic {
  let assert Ok(value) = json.parse(raw(home, file), decode.dynamic)
  value
}

fn at(value: Dynamic, path: List(String)) -> Dynamic {
  let assert Ok(found) = decode.run(value, decode.at(path, decode.dynamic))
    as { "missing " <> string.join(path, ".") }
  found
}

fn field(value: Dynamic, name: String) -> Result(Dynamic, Nil) {
  decode.run(value, decode.at([name], decode.dynamic))
  |> result.replace_error(Nil)
}

fn text(value: Dynamic, name: String) -> String {
  decode.run(value, decode.at([name], decode.string)) |> result.unwrap("")
}

/// The accounts saved under `store`, a single object read as a list of one.
fn values(creds: Dynamic, store: String) -> List(Dynamic) {
  case field(at(creds, ["accounts"]), store) {
    Error(Nil) -> []
    Ok(saved) ->
      decode.run(saved, decode.list(decode.dynamic))
      |> result.unwrap([saved])
  }
}

fn ids(accounts: List(Dynamic)) -> List(String) {
  list.map(accounts, text(_, "_albedo_account_id"))
}

fn first_id(accounts: List(Dynamic)) -> Dynamic {
  let assert [first, ..] = ids(accounts)
  dyn(first)
}

/// Every string anywhere in a JSON document.
fn strings(value: Dynamic) -> Set(String) {
  case decode.run(value, decode.string) {
    Ok(text) -> set.from_list([text])
    Error(_) ->
      case decode.run(value, decode.list(decode.dynamic)) {
        Ok(items) ->
          list.fold(items, set.new(), fn(all, item) {
            set.union(all, strings(item))
          })
        Error(_) ->
          case decode.run(value, decode.dict(decode.string, decode.dynamic)) {
            Ok(object) ->
              dict.fold(object, set.new(), fn(all, _, item) {
                set.union(all, strings(item))
              })
            Error(_) -> set.new()
          }
      }
  }
}

fn add_profile(home: String, name: String, profile: Json) -> Nil {
  let assert Ok(config) =
    json.parse(
      raw(home, "config.json"),
      decode.dict(decode.string, decode.dynamic),
    )
  let assert Ok(profiles) =
    decode.run(
      at(dyn(config), ["providers"]),
      decode.dict(decode.string, decode.dynamic),
    )
  let profiles = dict.insert(profiles, name, dyn_json(profile))
  write_raw(
    home,
    "config.json",
    encode(dyn(dict.insert(config, "providers", dyn(profiles)))),
  )
}

fn dyn_json(value: Json) -> Dynamic {
  let assert Ok(parsed) = json.parse(json.to_string(value), decode.dynamic)
  parsed
}

fn encode(value: Dynamic) -> String {
  iolist_to_binary(json_encode(value))
}

@external(erlang, "json", "encode")
fn json_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(value: Dynamic) -> String

@external(erlang, "gleam_stdlib", "identity")
fn dyn(value: a) -> Dynamic

// ---- homes ------------------------------------------------------------------

fn fixture(name: String, run: fn(String) -> Nil) -> Nil {
  use home <- scratch
  list.each(["config.json", "creds.json"], fn(file) {
    case read_file(fixtures <> name <> "/" <> file) {
      Ok(bytes) -> write_raw(home, file, bytes)
      Error(_) -> Nil
    }
  })
  run(home)
}

fn scratch(run: fn(String) -> Nil) -> Nil {
  let home = "/tmp/albedo-account-migration-test-" <> ids.random_hex(8)
  let assert True = make_dir(home) == ok()
  let saved =
    list.map(environment, fn(name) { #(name, albedo_env.lookup(name)) })
  list.each(environment, albedo_env.unset)
  run(home)
  list.each(saved, fn(entry) {
    case entry.1 {
      Some(value) -> albedo_env.set(entry.0, value)
      None -> albedo_env.unset(entry.0)
    }
  })
  let _ = del_dir_r(home)
  Nil
}

fn with_env(name: String, value: String, run: fn() -> Nil) -> Nil {
  albedo_env.set(name, value)
  run()
  albedo_env.unset(name)
}

fn write(home: String, file: String, value: Json) -> Nil {
  write_raw(home, file, json.to_string(value))
}

fn write_raw(home: String, file: String, text: String) -> Nil {
  let assert True = write_file(home <> "/" <> file, text) == ok()
  Nil
}

fn raw(home: String, file: String) -> String {
  let assert Ok(text) = read_file(home <> "/" <> file)
  text
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
