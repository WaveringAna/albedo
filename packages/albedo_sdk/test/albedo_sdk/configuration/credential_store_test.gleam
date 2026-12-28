import albedo_bytes/ids
import albedo_bytes/term
import albedo_env
import albedo_file
import albedo_json
import albedo_model as model_types
import albedo_property
import albedo_protect
import albedo_sdk/accounts
import albedo_sdk/auth_accounts
import albedo_sdk/credential_store
import albedo_sdk/credentials
import albedo_sdk/key_accounts
import albedo_sdk/key_environment
import albedo_sdk/model_lists
import albedo_sdk/oauth
import albedo_sdk/profiles
import albedo_sdk/settings
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck

fn with_temp_dir(name: String, body: fn(String) -> a) -> a {
  let dir =
    albedo_file.join("/tmp", "albedo_sdk_" <> name <> "_" <> ids.random_hex(8))
  let assert Ok(Nil) = albedo_file.make_directory(dir)
  albedo_protect.finally(fn() -> a { body(dir) }, fn() -> Nil {
    let _ = albedo_file.delete_tree(dir)
    Nil
  })
}

pub fn credential_store_write_json_vs_bytes_property_test() -> Nil {
  let empty_list = qcheck.return(credential_store.to_dynamic([]))
  let byte_pair_list = qcheck.return(credential_store.to_dynamic([104, 105]))
  let ascii_list =
    qcheck.list_from(qcheck.bounded_int(0, 255))
    |> qcheck.map(credential_store.to_dynamic)
  let string_list =
    qcheck.list_from(qcheck.string())
    |> qcheck.map(credential_store.to_dynamic)
  let object_gen =
    qcheck.map2(
      qcheck.string(),
      qcheck.bounded_int(-1000, 1000),
      fn(k: String, v: Int) -> Dynamic {
        dict.from_list([
          #("key", credential_store.to_dynamic(k)),
          #("count", credential_store.to_dynamic(v)),
        ])
        |> credential_store.to_dynamic
      },
    )
  let nested_list =
    qcheck.list_from(object_gen)
    |> qcheck.map(credential_store.to_dynamic)
  let primitive_gen =
    qcheck.from_generators(
      qcheck.map(qcheck.bool(), credential_store.to_dynamic),
      [
        qcheck.map(qcheck.bounded_int(-5000, 5000), credential_store.to_dynamic),
        qcheck.return(term.json_null()),
      ],
    )
  let json_value_gen =
    qcheck.from_generators(empty_list, [
      byte_pair_list,
      ascii_list,
      string_list,
      object_gen,
      nested_list,
      primitive_gen,
    ])

  let sub_byte = credential_store.to_dynamic(<<1:size(3)>>)
  let bad_tuple = credential_store.to_dynamic(#(1, 2))

  let byte_gen =
    qcheck.list_from(qcheck.bounded_int(0, 255))
    |> qcheck.map(bit_array_from_bytes)

  with_temp_dir("cred_write", fn(dir: String) -> Nil {
    let case_gen =
      qcheck.map2(
        json_value_gen,
        byte_gen,
        fn(json_val: Dynamic, raw_bytes: BitArray) -> #(Dynamic, BitArray) {
          #(json_val, raw_bytes)
        },
      )

    albedo_property.run(60, case_gen, fn(sample: #(Dynamic, BitArray)) -> Nil {
      let #(json_val, raw_bytes) = sample
      let json_path = albedo_file.join(dir, "value.json")
      let assert Ok(Nil) = credential_store.write(json_path, json_val)
      let assert Ok(written_bytes) = albedo_file.read(json_path)
      let assert Ok(decoded) = albedo_json.decode(written_bytes)
      assert albedo_json.encode(decoded) == albedo_json.encode(json_val)

      let raw_path = albedo_file.join(dir, "raw.bin")
      let assert Ok(Nil) =
        credential_store.write(raw_path, credential_store.to_dynamic(raw_bytes))
      let assert Ok(read_raw) = albedo_file.read(raw_path)
      assert read_raw == raw_bytes

      let bad_path = albedo_file.join(dir, "bad.json")
      assert credential_store.write(bad_path, sub_byte) != Ok(Nil)
      assert credential_store.write(bad_path, bad_tuple) != Ok(Nil)
    })
  })
}

pub fn credential_store_and_accounts_malformed_state_test() -> Nil {
  with_temp_dir("cred_malformed", fn(dir: String) -> Nil {
    let config_path = albedo_file.join(dir, "config.json")
    let creds_path = albedo_file.join(dir, "creds.json")

    // credential_store.binding with non-object providers
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<"{\"providers\":\"bad\"}":utf8>>)
    let assert Error(_) = credential_store.binding(dir, "openai", [])

    // credential_store.binding with non-object profile config
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<"{\"providers\":{\"openai\":123}}":utf8>>)
    let assert Error(_) = credential_store.binding(dir, "openai", [])

    // credentials InlineKey reread / renew / mark return clean Error
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<
        "{\"providers\":{\"openai\":{\"apiKey\":\"sk-inline\"}}}":utf8,
      >>)
    let inline_decoder = decode.at(["apiKey"], decode.string)
    let assert Ok([inline_account]) =
      credentials.candidates(
        dir,
        "accounts",
        "openai",
        inline_decoder,
        key_environment.empty(),
      )
    let assert Error(_) =
      credentials.reread(
        inline_account,
        inline_decoder,
        fn(k: String) -> String { k },
      )
    let assert Error(_) =
      credentials.renew(
        inline_account,
        inline_decoder,
        fn(k: String) -> String { k },
        fn(k: String) -> json.Json {
          json.object([#("apiKey", json.string(k))])
        },
        fn(k: String) -> Result(String, String) { Ok(k) },
      )
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<
        "{\"providers\":{\"openai\":\"not-an-object\"}}":utf8,
      >>)
    let assert Error(_) = credentials.mark(inline_account, 1000, None)

    // credentials stored account after creds.json turns corrupt
    let assert Ok(Nil) =
      albedo_file.write(creds_path, <<
        "{\"accounts\":{\"accounts\":[{\"apiKey\":\"sk-stored\",\"_albedo_account_id\":\"id1\"}]}}":utf8,
      >>)
    let assert Ok([stored_account]) =
      credentials.accounts(dir, "accounts", inline_decoder)
    let assert Ok(Nil) =
      albedo_file.write(creds_path, <<"{\"accounts\":\"corrupt\"}":utf8>>)
    let assert Error(_) =
      credentials.reread(
        stored_account,
        inline_decoder,
        fn(k: String) -> String { k },
      )
    let assert Error(_) = credentials.mark(stored_account, 2000, Some("tokens"))

    // key_accounts.mark_limited rejects unknown source or bad env id cleanly
    let assert Ok(Nil) =
      albedo_file.write(creds_path, <<
        "{\"accounts\":{\"accounts\":[{\"type\":\"key\",\"source\":\"bogus\",\"apiKey\":\"sk-1\",\"_albedo_account_id\":\"id-a\"},{\"type\":\"key\",\"source\":\"env\",\"apiKey\":\"sk-2\",\"_albedo_account_id\":\"bad-id\"}]}}":utf8,
      >>)
    let profile =
      key_accounts.Profile(
        home: dir,
        store: "accounts",
        name: "openai",
        keys: key_environment.empty(),
      )
    let assert Ok(loaded_keys) = key_accounts.stored(profile)
    assert list.length(loaded_keys) == 2
    list.each(loaded_keys, fn(account: key_accounts.Account) -> Nil {
      let assert Error(_) =
        key_accounts.mark_limited(account, model_types.Brief)
      Nil
    })

    // accounts.mark_exact refuses corrupt limitedMeters without rewriting creds.json
    let bad_limit_bytes = <<
      "{\"accounts\":{\"accounts\":[{\"apiKey\":\"k1\",\"limitedMeters\":[]}]}}":utf8,
    >>
    let assert Ok(Nil) = albedo_file.write(creds_path, bad_limit_bytes)
    assert accounts.mark_exact(
        creds_path,
        "accounts",
        fn(_: Dynamic) -> Bool { True },
        1234,
        Some("tokens"),
      )
      == Error("credential limit state is invalid")
    assert albedo_file.read(creds_path) == Ok(bad_limit_bytes)
  })
}

pub fn profiles_settings_and_auth_accounts_malformed_test() -> Nil {
  with_temp_dir("profiles_settings_auth", fn(dir: String) -> Nil {
    let config_path = albedo_file.join(dir, "config.json")
    let creds_path = albedo_file.join(dir, "creds.json")

    // select_default reports a provider the saved configuration lacks
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<
        "{\"providers\":{\"fake\":{\"extension\":\"fake\",\"model\":\"m\",\"protocol\":\"responses\"}}}":utf8,
      >>)
    assert profiles.select_default(dir, "openai", "gpt-4o")
      == Error(profiles.explain(profiles.ActiveMissing))

    assert_settings_read_errors(dir)

    // auth_accounts.signed_in / joined / account_projection return Error on corrupt inputs
    let account_fn = fn(_: Dynamic) -> oauth.Account {
      oauth.account(
        id: "id-1",
        label: "Demo",
        detail: "Detail",
        selected: False,
      )
    }
    let assert Error(_) =
      auth_accounts.signed_in(
        credential_store.to_dynamic("bad"),
        "accounts",
        credential_store.to_dynamic(dict.new()),
        account_fn,
        "id-1",
        "openai",
      )
    let assert Error(_) =
      auth_accounts.signed_in(
        credential_store.to_dynamic(dict.new()),
        "accounts",
        credential_store.to_dynamic("bad"),
        account_fn,
        "id-1",
        "openai",
      )
    let bad_providers_doc =
      dict.from_list([#("providers", credential_store.to_dynamic("bad"))])
      |> credential_store.to_dynamic
    let assert Error(_) =
      auth_accounts.joined(
        bad_providers_doc,
        False,
        credential_store.to_dynamic(dict.new()),
        "accounts",
        "ext",
        "id-1",
        None,
      )
    let assert Error(_) =
      auth_accounts.joined(
        credential_store.to_dynamic("bad"),
        False,
        credential_store.to_dynamic(dict.new()),
        "accounts",
        "ext",
        "id-1",
        None,
      )
    let assert Ok(Nil) =
      albedo_file.write(config_path, <<"{\"providers\":\"bad\"}":utf8>>)
    let assert Ok(Nil) = albedo_file.write(creds_path, <<"{}":utf8>>)
    let assert Error(_) =
      auth_accounts.account_projection(dir, [], key_environment.empty())
    Nil
  })
}

fn assert_settings_read_errors(dir: String) -> Nil {
  // rename_key and update report the read failure a settings load reports
  // for the same extensions.json
  let ext_dir = albedo_file.join(dir, "extensions.json")
  let demo_section =
    settings.section(
      "demo",
      "Demo",
      settings.Tools,
      [
        settings.field(settings.whole("count", "Count", "Demo count", 1, 0, 10)),
      ],
      decode.at(["count"], decode.int),
      fn(x: Int) -> Result(Int, String) { Ok(x) },
    )
  let loaded = fn() { settings.load("demo", decode.dynamic, dynamic.nil()) }
  let saved_home = albedo_env.lookup("ALBEDO_HOME")
  albedo_protect.finally(
    fn() -> Nil {
      let _ = albedo_env.set("ALBEDO_HOME", dir)
      let assert Ok(Nil) = albedo_file.make_directory(ext_dir)
      let assert Error(unreadable) = loaded()
      assert settings.rename_key(dir, settings.Root, "old", "new")
        == Error(unreadable)
      let assert Ok(Nil) = albedo_file.delete_tree(ext_dir)

      let huge = string.repeat("a", 1_048_600)
      let assert Ok(Nil) =
        albedo_file.write(ext_dir, bit_array.from_string("\"" <> huge <> "\""))
      let assert Error(oversized) = loaded()
      assert settings.rename_key(dir, settings.Root, "old", "new")
        == Error(oversized)

      let assert Ok(Nil) = albedo_file.write(ext_dir, <<"[]":utf8>>)
      let assert Error(not_object) = loaded()
      assert settings.update(
          demo_section,
          fn(x: Int) -> List(settings.Edit) {
            [settings.Set(key: "count", value: json.int(x))]
          },
          fn(x: Int) -> Result(Int, String) { Ok(x) },
        )
        == Error(not_object)
    },
    fn() -> Nil {
      case saved_home {
        Some(prev) -> {
          let _ = albedo_env.set("ALBEDO_HOME", prev)
          Nil
        }
        None -> {
          let _ = albedo_env.unset("ALBEDO_HOME")
          Nil
        }
      }
    },
  )
}

fn bit_array_from_bytes(codes: List(Int)) -> BitArray {
  pack_bytes(codes, <<>>)
}

fn pack_bytes(codes: List(Int), acc: BitArray) -> BitArray {
  case codes {
    [] -> acc
    [code, ..rest] -> pack_bytes(rest, <<acc:bits, code:8>>)
  }
}

pub fn renewal_releases_the_settings_lock_while_waiting_for_the_provider_test() -> Nil {
  with_temp_dir("renewal", fn(home) {
    let path = albedo_file.join(home, "creds.json")
    let assert Ok(Nil) =
      albedo_file.write(path, <<
        "{\"accounts\":{\"provider\":{\"id\":\"one\",\"access\":\"old\",\"_albedo_account_id\":\"one\"}}}":utf8,
      >>)
    let decoder = {
      use id <- decode.field("id", decode.string)
      use token <- decode.field("access", decode.string)
      decode.success(#(id, token))
    }
    let assert Ok([account]) = credentials.accounts(home, "provider", decoder)
    let entered = process.new_subject()
    let answers = process.new_subject()
    let run = fn() {
      process.send(
        answers,
        credentials.renew(
          account,
          decoder,
          fn(value) { value.0 },
          fn(value) { json.object([#("access", json.string(value.1))]) },
          fn(value) {
            case value.1 {
              "old" -> {
                let resume = process.new_subject()
                process.send(entered, resume)
                use Nil <- result.map(
                  process.receive(resume, 10_000)
                  |> result.replace_error("refresh gate timed out"),
                )
                #(value.0, "new")
              }
              _ -> Ok(value)
            }
          },
        ),
      )
    }
    let _ = process.spawn_unlinked(run)
    let assert Ok(resume) = process.receive(entered, 10_000)
    let _ = process.spawn_unlinked(run)
    let reader = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        process.send(reader, credentials.accounts(home, "provider", decoder))
      })
    let read_before_resume = process.receive(reader, 10_000)
    process.send(resume, Nil)
    let assert Ok(Ok([previous])) = read_before_resume
    assert credentials.value(previous) == #("one", "old")
    let assert Ok(Ok(first)) = process.receive(answers, 10_000)
    let assert Ok(Ok(second)) = process.receive(answers, 10_000)
    assert credentials.value(first) == #("one", "new")
    assert credentials.value(second) == #("one", "new")
    Nil
  })
}

pub fn model_list_caches_keep_homes_separate_test() -> Nil {
  with_temp_dir("lists_a", fn(first) {
    with_temp_dir("lists_b", fn(second) {
      let saved = albedo_env.lookup("ALBEDO_HOME")
      albedo_protect.finally(
        fn() {
          albedo_env.set("ALBEDO_HOME", first)
          let owner = ids.random_hex(8)
          assert model_lists.refetch(owner, "shared", fn() { Ok(["first"]) })
            == Ok(["first"])
          albedo_env.set("ALBEDO_HOME", second)
          assert model_lists.saved(owner, "shared") == Error(Nil)
          assert model_lists.refetch(owner, "shared", fn() { Ok(["second"]) })
            == Ok(["second"])
          albedo_env.set("ALBEDO_HOME", first)
          assert model_lists.saved(owner, "shared") == Ok(["first"])
          Nil
        },
        fn() {
          case saved {
            Some(home) -> albedo_env.set("ALBEDO_HOME", home)
            None -> albedo_env.unset("ALBEDO_HOME")
          }
        },
      )
    })
  })
}

pub fn an_empty_account_list_leaves_a_profile_unbound_test() -> Nil {
  with_temp_dir("cred_empty_ids", fn(dir: String) -> Nil {
    let assert Ok(Nil) =
      albedo_file.write(albedo_file.join(dir, "config.json"), <<
        "{\"providers\":{\"openai\":{\"extension\":\"openai\",\"accountIds\":[]}}}":utf8,
      >>)
    let assert Ok(Nil) =
      albedo_file.write(albedo_file.join(dir, "creds.json"), <<
        "{\"accounts\":{\"openai\":[{\"type\":\"key\",\"apiKey\":\"sk-saved\",\"label\":\"saved\",\"_albedo_account_id\":\"saved-one\"}]}}":utf8,
      >>)
    let profile =
      key_accounts.Profile(dir, "openai", "openai", key_environment.empty())
    let assert Ok(Some(account)) = key_accounts.select(profile, "session")
    assert key_accounts.key(account) == "sk-saved"
  })
}
