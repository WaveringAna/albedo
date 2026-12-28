//// Bedrock API selection is extension-owned. Replay keeps chat_completions.
//// Saved profiles preserve omitted Messages mode and explicit API selection.

import albedo/platform/settings/settings
import albedo_env
import albedo_model as types
import albedo_sdk/key_environment
import albedo_sdk/profiles as configuration
import albedo_sdk/settings_store
import albedo_wire/settings as wire
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should

fn profile(api: List(#(String, Dynamic))) -> Dynamic {
  dynamic.properties([
    #(dynamic.string("extension"), dynamic.string("bedrock")),
    #(dynamic.string("model"), dynamic.string(" amazon.nova-pro-v1:0 ")),
    #(dynamic.string("protocol"), dynamic.string("chat_completions")),
    ..list.map(api, fn(field) { #(dynamic.string(field.0), field.1) })
  ])
}

pub fn bedrock_default_api_stays_omitted_test() -> Nil {
  let assert Ok(saved) = configuration.validate_profile("bedrock", profile([]))
  saved.api |> should.equal(None)
  saved.protocol |> should.equal(types.ChatCompletions)
  let assert Ok(normalized) =
    configuration.normalize_profile("bedrock", profile([]))
  dict.has_key(normalized, "api") |> should.be_false
  let assert Ok(model) = dict.get(normalized, "model")
  decode.run(model, decode.string) |> should.equal(Ok("amazon.nova-pro-v1:0"))
}

pub fn saved_config_validation_rejects_unknown_bedrock_api_test() -> Nil {
  let named =
    dynamic.properties([
      #(dynamic.string("active"), dynamic.string("bedrock")),
      #(
        dynamic.string("providers"),
        dynamic.properties([
          #(
            dynamic.string("bedrock"),
            profile([#("api", dynamic.string("unknown"))]),
          ),
        ]),
      ),
    ])
  configuration.validate_saved_config(named)
  |> result.is_error
  |> should.be_true
}

/// Direct settings publisher checks use a disposable home, with no daemon or
/// listener. Failed validation and stale ETags cannot change its documents.
pub fn http_profile_patch_roundtrip_and_cas_test() -> Nil {
  use home <- with_home
  write(
    home,
    json.object([
      #("unrelated", json.object([#("keep", json.bool(True))])),
      #("active", json.string("aws")),
      #(
        "providers",
        json.object([
          #(
            "aws",
            json.object([
              #("extension", json.string("bedrock")),
              #("model", json.string("fixture")),
              #("protocol", json.string("chat_completions")),
              #("custom", json.string("keep")),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let #(before, tag0) = observe(home)
  let assert Ok(plain_provider) = configuration.named(home, "aws")
  aws(before, "api") |> should.equal(settings_store.null())
  aws(before, "account_id") |> should.equal(settings_store.null())
  aws(before, "account_ids") |> should.equal(settings_store.null())
  let assert Ok(changed) =
    patch(home, tag0, [#("api", json.string("converse"))])
  let tag1 = changed.etag
  tag1 |> should.not_equal(tag0)
  let assert Ok(aws_profile) = dict.get(changed.value.profiles, "aws")
  aws_profile.api |> should.equal(Some(Some(wire.ProviderProfileApiConverse)))
  let #(observed1, observed_tag1) = observe(home)
  observed_tag1 |> should.equal(tag1)
  let assert Ok(converse_provider) = configuration.named(home, "aws")
  converse_provider |> should.not_equal(plain_provider)
  aws(observed1, "api") |> should.equal(dynamic.string("converse"))
  aws(observed1, "account_id") |> should.equal(settings_store.null())
  aws(observed1, "account_ids") |> should.equal(settings_store.null())
  let assert Ok(model_changed) =
    patch(home, tag1, [#("model", json.string("changed"))])
  let #(observed2, tag2) = observe(home)
  model_changed.etag |> should.equal(tag2)
  aws(observed2, "api") |> should.equal(dynamic.string("converse"))
  aws(observed2, "protocol") |> should.equal(dynamic.string("chat_completions"))
  aws(observed2, "model") |> should.equal(dynamic.string("changed"))
  let assert Ok(before_messages_provider) = configuration.named(home, "aws")
  let saved = stored(home, "config.json")
  decode.run(saved, decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))
  decode.run(saved, decode.at(["providers", "aws", "custom"], decode.string))
  |> should.equal(Ok("keep"))
  let bytes = document_bytes(home)
  let assert Error(#(412, "precondition_failed", _)) =
    patch(home, tag0, [#("api", json.string("messages"))])
  document_bytes(home) |> should.equal(bytes)
  list.each(
    [
      json.string(""),
      json.string("unknown"),
      json.string("converse_stream"),
      json.string("Converse"),
      json.string(" converse"),
      json.null(),
      json.int(1),
      json.bool(True),
    ],
    fn(api) {
      let assert Error(#(400, "invalid_request", _)) =
        patch(home, tag2, [#("api", api)])
      document_bytes(home) |> should.equal(bytes)
      observe(home).1 |> should.equal(tag2)
    },
  )
  let assert Ok(_) = patch(home, tag2, [#("api", json.string("messages"))])
  let #(observed3, _) = observe(home)
  aws(observed3, "api") |> should.equal(dynamic.string("messages"))
  let assert Ok(messages_provider) = configuration.named(home, "aws")
  messages_provider |> should.not_equal(before_messages_provider)
  aws(observed3, "account_id") |> should.equal(settings_store.null())
  aws(observed3, "account_ids") |> should.equal(settings_store.null())
  rotation_roundtrip(home)
}

fn rotation_roundtrip(home: String) -> Nil {
  let assert Ok(config) = settings_store.load(home, "config.json")
  let assert Ok(profiles) =
    dict.get(config, "providers")
    |> result.try(fn(found) {
      decode.run(found, decode.dict(decode.string, decode.dynamic))
      |> result.replace_error(Nil)
    })
  let key_profile =
    dynamic.properties([
      #(dynamic.string("extension"), dynamic.string("openai")),
      #(dynamic.string("model"), dynamic.string("fixture")),
      #(dynamic.string("baseUrl"), dynamic.string("http://127.0.0.1:1/v1")),
      #(dynamic.string("protocol"), dynamic.string("chat_completions")),
    ])
  let profiles = dict.insert(profiles, "aws", key_profile)
  write_document(
    home,
    "config.json",
    to_dynamic(dict.insert(config, "providers", to_dynamic(profiles))),
  )
  let #(_, tag0) = observe(home)
  let assert Ok(_) =
    patch(home, tag0, [#("api_key", json.string("fixture-key-one"))])
  let #(first, tag1) = observe(home)
  let assert Ok(first_id) = decode.run(aws(first, "account_id"), decode.string)
  aws(first, "account_ids") |> should.equal(settings_store.null())
  let assert Ok(_) =
    patch(home, tag1, [#("api_key", json.string("fixture-key-two"))])
  let #(second, tag2) = observe(home)
  let assert Ok(second_id) =
    decode.run(aws(second, "account_id"), decode.string)
  second_id |> should.not_equal(first_id)
  aws(second, "account_ids") |> should.equal(settings_store.null())
  aws(second, "has_key") |> should.equal(dynamic.bool(True))
  let bytes = document_bytes(home)
  let ids = json.array([first_id, second_id], json.string)
  let assert Error(#(400, "credential_conflict", _)) =
    patch(home, tag2, [#("account_ids", ids)])
  document_bytes(home) |> should.equal(bytes)
  let assert Ok(_) =
    patch(home, tag2, [#("account_id", json.null()), #("account_ids", ids)])
  let #(rotating, tag3) = observe(home)
  aws(rotating, "account_id") |> should.equal(settings_store.null())
  decode.run(aws(rotating, "account_ids"), decode.list(decode.string))
  |> should.equal(Ok([first_id, second_id]))
  let assert Ok(_) = patch(home, tag3, [#("model", json.string("changed"))])
  let #(unchanged, tag4) = observe(home)
  decode.run(aws(unchanged, "account_ids"), decode.list(decode.string))
  |> should.equal(Ok([first_id, second_id]))
  let assert Ok(_) =
    patch(home, tag4, [
      #("account_ids", json.null()),
      #("account_id", json.string(first_id)),
    ])
  let #(pinned, _) = observe(home)
  aws(pinned, "account_id") |> should.equal(dynamic.string(first_id))
  aws(pinned, "account_ids") |> should.equal(settings_store.null())
  decode.run(
    stored(home, "config.json"),
    decode.at(["providers", "aws", "apiKey"], decode.dynamic),
  )
  |> result.is_error
  |> should.be_true
  decode.run(
    stored(home, "creds.json"),
    decode.at(["providers", "aws"], decode.dynamic),
  )
  |> result.is_error
  |> should.be_true
}

pub fn invalid_bedrock_api_only_disables_its_profile_test() -> Nil {
  use home <- with_home
  let good = [
    #("extension", json.string("bedrock")),
    #("model", json.string("fixture")),
    #("protocol", json.string("chat_completions")),
  ]
  write(
    home,
    json.object([
      #("active", json.string("good")),
      #(
        "providers",
        json.object([
          #("good", json.object([#("api", json.string("converse")), ..good])),
          #("bad", json.object([#("api", json.string("unknown")), ..good])),
        ]),
      ),
    ]),
  )
  let assert Ok(_) = configuration.active(home)
  let assert Ok(_) = configuration.named(home, "good")
  let assert Error(_) = configuration.named(home, "bad")
  let assert Ok([_, _]) = configuration.profiles(home)
  Nil
}

/// A profile field of the observed providers group, null when absent.
fn aws(group: Dynamic, field: String) -> Dynamic {
  decode.run(group, decode.at(["profiles", "aws", field], decode.dynamic))
  |> result.unwrap(settings_store.null())
}

fn observe(home: String) -> #(Dynamic, String) {
  let assert Ok(settings.GroupSnapshot(value, Some(tag))) =
    settings.observe_group(home, Some(settings.Providers), [], None, fn(_) {
      True
    })
  #(value, tag)
}

fn patch(
  home: String,
  tag: String,
  change: List(#(String, json.Json)),
) -> Result(wire.ProviderSettingsResource, settings.Refusal) {
  let assert Ok(value) =
    json.parse(
      json.to_string(
        json.object([
          #("profiles", json.object([#("aws", json.object(change))])),
        ]),
      ),
      decode.dynamic,
    )
  use publication <- result.map(
    settings.patch_group(
      home,
      settings.Providers,
      tag,
      value,
      ["bedrock", "openai"],
      [],
      fn(_) { panic as "unused resolver" },
      fn(_, _) { panic as "unused defaults" },
      fn(_, publish) { publish() },
      [],
      None,
      key_environment.empty(),
      fn(_) { True },
    ),
  )
  let assert settings.ProviderResource(resource) = publication.resource
  resource
}

/// A saved document as the store reads it.
fn stored(home: String, file: String) -> Dynamic {
  let assert Ok(document) = settings_store.load(home, file)
  to_dynamic(document)
}

fn document_bytes(home: String) -> List(Result(BitArray, Dynamic)) {
  list.map(["config.json", "creds.json", "settings-revisions.json"], fn(name) {
    read_file(home <> "/" <> name)
  })
}

fn write(home: String, config: json.Json) -> Nil {
  let assert True =
    write_file(home <> "/config.json", <<json.to_string(config):utf8>>) == ok()
  Nil
}

fn write_document(home: String, file: String, value: Dynamic) -> Nil {
  let assert True =
    write_file(home <> "/" <> file, settings_store.encode(value)) == ok()
  Nil
}

/// Runs `run` in a fresh home under the test run's TMPDIR, removed after.
fn with_home(run: fn(String) -> Nil) -> Nil {
  let root = albedo_env.lookup("TMPDIR") |> option.unwrap("/tmp")
  let home =
    root
    <> "/albedo-configuration-"
    <> int.to_string(unique_integer([Positive]))
  let assert True = make_dir(home) == ok()
  run(home)
  let assert True = del_dir_r(home) == ok()
  Nil
}

type UniqueOption {
  Positive
}

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(UniqueOption)) -> Int

/// `ok`, which these file calls answer on success.
fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)
