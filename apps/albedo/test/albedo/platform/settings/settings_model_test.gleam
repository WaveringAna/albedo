//// Settings groups as a model (robot-docs/settings.md, "HTTP resources" and
//// "Persistence and recovery"), on real files with no daemon. Generated runs
//// mix patches to three groups (valid and invalid candidates, under a fresh,
//// stale or missing ETag), documents corrupted and repaired, a home that
//// refuses writes, and two writers racing on one ETag. After every step the
//// documents' bytes are read, not their projection, since a projection hides
//// a partial write:
////
//// - a patch without If-Match answers 428 and one with a stale ETag 412;
//// - a refused or failed patch, and any patch while a document is unreadable,
////   leaves every byte as it was;
//// - an accepted patch changes only its group's documents and the revision
////   record, bumps only its group's revision, by one, and only when a
////   document changed; other groups keep their ETags;
//// - fields no candidate names (another profile's endpoint and account, the
////   saved key, other sections of a document) survive every accepted patch;
//// - of two patches racing on one ETag, at most one changes anything;
//// - no group's projection holds a saved secret.

import albedo/platform/settings/settings
import albedo/support/scratch
import albedo_json
import albedo_property
import albedo_sdk/key_environment
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import qcheck

const config =
  "{\"active\": \"a\", \"unrelated\": {\"kept\": true}, \"providers\": {
    \"a\": {\"extension\": \"openai\", \"model\": \"m\",
      \"baseUrl\": \"http://127.0.0.1:1/v1\", \"protocol\": \"chat_completions\",
      \"accountId\": \"k1\", \"requestEncodings\": {
        \"http://127.0.0.1:1/v1\": \"zstd\"}},
    \"b\": {\"extension\": \"bedrock\", \"model\": \"f\",
      \"protocol\": \"chat_completions\", \"apiKey\": \"legacy-key\"}}}"

const creds =
  "{\"accounts\": {\"openai\": [{\"type\": \"key\", \"apiKey\": \"sk-one\",
      \"endpoint\": \"http://127.0.0.1:1/v1\", \"label\": \"one\",
      \"_albedo_account_id\": \"k1\"}]},
    \"mcp\": {\"web\": {\"bearerToken\": \"bearer-secret\"}}}"

const extensions =
  "{\"enabled\": {\"x\": true}, \"raisedCaps\": {\"m1\": true},
    \"mcp\": {\"servers\": {\"web\": {\"type\": \"http\",
      \"url\": \"https://example.test/mcp\"}}}}"

const secrets = ["sk-one", "legacy-key", "bearer-secret", "z-secret"]

const documents = [
  "config.json", "creds.json", "extensions.json", "capabilities.json",
  "picker.json", "settings-revisions.json", ".settings-recovery",
]

const groups = ["ui", "models", "providers"]

/// The documents a group's accepted patch may change.
fn owned(group: String) -> List(String) {
  case group {
    "ui" -> ["picker.json"]
    "models" -> ["extensions.json"]
    _ -> ["config.json", "creds.json"]
  }
}

/// Candidates per group: valid ones that change something or nothing, and
/// invalid ones.
fn candidates(group: String) -> List(String) {
  case group {
    "ui" -> [
      "{\"thinking\": true}", "{\"thinking\": false}", "{\"tools\": true}",
      "{\"assistant_name\": \"Luna\"}", "{\"tools\": 1}",
      "{\"web_allow\": \"a\"}",
    ]
    "models" -> [
      "{\"raised_caps\": {\"m1\": false}}", "{\"raised_caps\": {\"m2\": true}}",
      "{\"compact_at\": {\"m\": 100000}}", "{\"compact_at\": {\"m\": null}}",
      "{\"compact_at\": {\"m\": 0}}",
    ]
    _ -> [
      "{\"profiles\": {\"a\": {\"model\": \"m2\"}}}",
      "{\"profiles\": {\"b\": {\"model\": \"g\"}}}",
      "{\"profiles\": {\"z\": {\"extension\": \"bedrock\", \"model\": \"f\", \"protocol\": \"chat_completions\"}}}",
      "{\"profiles\": {\"z\": null}}", "{\"default_profile\": \"b\"}",
      "{\"default_profile\": \"zz\"}", "{\"profiles\": {\"b\": {\"nope\": 1}}}",
      "{\"profiles\": {\"z\": {\"extension\": \"bedrock\", \"model\": \"f\", \"protocol\": \"chat_completions\", \"api_key\": \"z-secret\"}}}",
      "{\"profiles\": {\"z\": {\"model\": \"g\"}}}",
      "{\"profiles\": {\"z\": {\"api_key\": null}}}",
    ]
  }
}

type Etag {
  Fresh
  Stale
  Missing
}

type Op {
  Patch(group: Int, candidate: Int, etag: Etag)
  Race(group: Int, first: Int, second: Int)
  Corrupt(document: Int)
  Repair
  Writable(Bool)
}

fn op() -> qcheck.Generator(Op) {
  let group = qcheck.bounded_int(0, 2)
  let candidate = qcheck.bounded_int(0, 9)
  let etag =
    qcheck.from_weighted_generators(#(6, qcheck.return(Fresh)), [
      #(2, qcheck.return(Stale)),
      #(1, qcheck.return(Missing)),
    ])
  // Profile z's own changes, under a fresh ETag, so its key is saved,
  // kept, removed and deleted often.
  let profile_z =
    qcheck.from_generators(qcheck.return(7), [
      qcheck.return(8),
      qcheck.return(9),
      qcheck.return(3),
      qcheck.return(2),
    ])
    |> qcheck.map(fn(candidate) { Patch(2, candidate, Fresh) })
  qcheck.from_weighted_generators(
    #(8, qcheck.map3(group, candidate, etag, Patch)),
    [
      #(4, profile_z),
      #(2, qcheck.map3(group, candidate, candidate, Race)),
      #(1, qcheck.map(qcheck.bounded_int(0, 2), Corrupt)),
      #(2, qcheck.return(Repair)),
      #(1, qcheck.map(qcheck.bool(), Writable)),
    ],
  )
}

fn pick(items: List(a), index: Int) -> a {
  let assert [first, ..] = items
  list.drop(items, index % list.length(items))
  |> list.first
  |> result.unwrap(first)
}

// ---- the home ---------------------------------------------------------------

fn bytes(home: String) -> List(#(String, Result(BitArray, Dynamic))) {
  list.map(documents, fn(name) { #(name, read_file(home <> "/" <> name)) })
}

fn revisions(home: String) -> dict.Dict(String, Int) {
  case read_file(home <> "/settings-revisions.json") {
    Ok(bits) ->
      json.parse_bits(bits, decode.dict(decode.string, decode.int))
      |> result.unwrap(dict.new())
    Error(_) -> dict.new()
  }
}

fn revision(home: String, group: String) -> Int {
  dict.get(revisions(home), group) |> result.unwrap(0)
}

fn modeled_group(name: String) -> settings.Group {
  case name {
    "ui" -> settings.UI
    "models" -> settings.Models
    "providers" -> settings.Providers
    "extensions" -> settings.Extensions
    _ -> panic as name
  }
}

fn etag(home: String, group: String) -> Result(String, Nil) {
  case
    settings.observe_group(home, Some(modeled_group(group)), [], None, fn(_) {
      True
    })
  {
    Ok(settings.GroupSnapshot(value, Some(etag))) -> {
      list.each(secrets, fn(secret) {
        assert !string.contains(albedo_json.encode(value), secret)
          as { group <> " projects a secret" }
      })
      Ok(etag)
    }
    _ -> Error(Nil)
  }
}

fn patch(
  home: String,
  group: String,
  etag: String,
  body: String,
) -> Result(settings.Publication, settings.Refusal) {
  let assert Ok(value) = albedo_json.decode(<<body:utf8>>)
  settings.patch_group(
    home,
    modeled_group(group),
    etag,
    value,
    ["openai", "bedrock"],
    [],
    fn(_) { Ok(dict.new()) },
    fn(current, _) { Ok(current) },
    fn(_, publish) { publish() },
    [],
    None,
    key_environment.empty(),
    fn(_) { True },
  )
}

/// What a run has seen: each group's ETags so far, newest first, and the
/// bytes of the documents it corrupted.
type Model {
  Model(
    seen: dict.Dict(String, List(String)),
    corrupt: List(#(String, BitArray)),
    writable: Bool,
    /// Profile z: absent, or present with or without a saved key.
    z: option.Option(Bool),
  )
}

/// Check one patch's answer against the bytes before and after it.
fn judged(
  home: String,
  model: Model,
  group: String,
  sent: Etag,
  current: Result(String, Nil),
  answer: Result(settings.Publication, settings.Refusal),
  before: List(#(String, Result(BitArray, Dynamic))),
  revisions_before: dict.Dict(String, Int),
  others_before: List(#(String, Result(String, Nil))),
) -> Nil {
  let after = bytes(home)
  let described = string.inspect(#(group, sent, answer))
  case answer, model.corrupt, model.writable {
    Error(#(status, _, _)), _, _ -> {
      assert after == before as { "a refusal wrote: " <> described }
      check_refusal(described, sent, model, status, current)
    }
    Ok(_), [_, ..], _ ->
      panic as { "accepted with a corrupt document: " <> described }
    Ok(_), [], writable -> {
      assert sent == Fresh as { "accepted without a fresh ETag: " <> described }
      let changed =
        check_changed_files(
          home,
          group,
          before,
          after,
          writable,
          revisions_before,
          described,
        )
      survivors(home, described)
      // A published document is the owner's alone.
      list.each(changed, fn(name) {
        assert mode(home <> "/" <> name) == 0o600
          as { name <> " was published readable by others: " <> described }
      })
      check_other_groups(
        home,
        group,
        others_before,
        revisions_before,
        described,
      )
    }
  }
}

fn check_refusal(
  described: String,
  sent: Etag,
  model: Model,
  status: Int,
  current: Result(String, Nil),
) -> Nil {
  case sent, model.corrupt {
    Missing, [] -> {
      assert status == 428 as described
    }
    Stale, [] ->
      case current {
        Ok(_) -> {
          assert status == 412 as described
        }
        Error(Nil) -> Nil
      }
    _, _ -> Nil
  }
}

fn check_changed_files(
  home: String,
  group: String,
  before: List(#(String, Result(BitArray, Dynamic))),
  after: List(#(String, Result(BitArray, Dynamic))),
  writable: Bool,
  revisions_before: dict.Dict(String, Int),
  described: String,
) -> List(String) {
  let changed = changed_files(before, after)
  let owned_changed =
    list.any(changed, fn(name) { list.contains(owned(group), name) })
  list.each(changed, fn(name) {
    assert list.contains(owned(group), name)
      || name == "settings-revisions.json"
      as { name <> " changed by " <> described }
  })
  let bumped =
    revision(home, group)
    - { dict.get(revisions_before, group) |> result.unwrap(0) }
  let expected = case owned_changed {
    True -> 1
    False -> 0
  }
  assert bumped == expected
    as { "revision moved by " <> int.to_string(bumped) <> ": " <> described }
  case writable {
    False -> {
      assert changed == [] as { "wrote while read-only: " <> described }
    }
    True -> Nil
  }
  changed
}

fn changed_files(
  before: List(#(String, Result(BitArray, Dynamic))),
  after: List(#(String, Result(BitArray, Dynamic))),
) -> List(String) {
  list.zip(before, after)
  |> list.filter_map(fn(pair) {
    case pair.0 == pair.1 {
      True -> Error(Nil)
      False -> Ok(pair.0.0)
    }
  })
}

fn check_other_groups(
  home: String,
  group: String,
  others_before: List(#(String, Result(String, Nil))),
  revisions_before: dict.Dict(String, Int),
  described: String,
) -> Nil {
  list.each(others_before, fn(other) {
    assert etag(home, other.0) == other.1
      as { other.0 <> " ETag moved by " <> described }
  })
  list.each(groups, fn(other) {
    case other == group {
      True -> Nil
      False -> {
        assert dict.get(revisions(home), other)
          == dict.get(revisions_before, other)
          as described
      }
    }
  })
}

/// What no candidate touches survives every accepted patch: profile a's
/// endpoint, account and request codings, the key account it uses, and the
/// sections of extensions.json besides the caps.
fn survivors(home: String, described: String) -> Nil {
  assert field(
      home,
      "config.json",
      ["providers", "a", "baseUrl"],
      decode.string,
    )
    == Ok("http://127.0.0.1:1/v1")
    as { "profile a lost its endpoint: " <> described }
  assert field(
      home,
      "config.json",
      ["providers", "a", "accountId"],
      decode.string,
    )
    == Ok("k1")
    as { "profile a lost its account: " <> described }
  assert field(
      home,
      "config.json",
      ["providers", "a", "requestEncodings"],
      decode.dict(decode.string, decode.string),
    )
    == Ok(dict.from_list([#("http://127.0.0.1:1/v1", "zstd")]))
    as { "profile a lost its request codings: " <> described }
  assert field(
      home,
      "creds.json",
      ["accounts", "openai"],
      decode.list(decode.at(["apiKey"], decode.string)),
    )
    == Ok(["sk-one"])
    as { "the saved key changed: " <> described }
  assert field(home, "extensions.json", ["enabled", "x"], decode.bool)
    == Ok(True)
    as { "extensions.json lost a section: " <> described }
  assert field(
      home,
      "extensions.json",
      ["mcp", "servers", "web", "url"],
      decode.string,
    )
    == Ok("https://example.test/mcp")
    as { "extensions.json lost its servers: " <> described }
}

fn field(
  home: String,
  file: String,
  path: List(String),
  decoder: decode.Decoder(a),
) -> Result(a, json.DecodeError) {
  let assert Ok(bits) = read_file(home <> "/" <> file)
  json.parse_bits(bits, decode.at(path, decoder))
}

/// Profile z after an accepted providers patch `body`: a key given is
/// saved, an omitted one kept, a null one removed, and a deleted profile
/// takes its key with it.
fn profile_z(z: option.Option(Bool), body: String) -> option.Option(Bool) {
  case
    string.contains(body, "\"z\": null"),
    string.contains(body, "\"z\""),
    string.contains(body, "z-secret"),
    string.contains(body, "\"api_key\": null")
  {
    True, _, _, _ -> None
    _, False, _, _ -> z
    _, True, True, _ -> Some(True)
    _, True, _, True -> Some(False)
    _, True, _, _ -> Some(option.unwrap(z, False))
  }
}

/// The projection and the saved files agree with the model about profile
/// z's key, and keys live only in creds.json.
fn keys(home: String, model: Model, described: String) -> Nil {
  case model.corrupt {
    [_, ..] -> Nil
    [] -> {
      let assert Ok(settings.GroupSnapshot(value, _)) =
        settings.observe_group(home, Some(settings.Providers), [], None, fn(_) {
          True
        })
      let projected =
        decode.run(value, decode.at(["profiles", "z", "has_key"], decode.bool))
        |> option.from_result
      assert projected == model.z
        as {
          "profile z reads "
          <> string.inspect(projected)
          <> " after "
          <> described
        }
      let assert Ok(config) = read_file(home <> "/config.json")
      assert !bit_contains(config, <<"z-secret":utf8>>)
        as "a key was saved in config.json"
      let assert Ok(creds) = read_file(home <> "/creds.json")
      assert bit_contains(creds, <<"z-secret":utf8>>)
        == { model.z == Some(True) }
        as { "creds.json and profile z disagree after " <> described }
    }
  }
}

fn bit_contains(haystack: BitArray, needle: BitArray) -> Bool {
  binary_match(haystack, needle) != atom.to_dynamic(atom.create("nomatch"))
}

@external(erlang, "binary", "match")
fn binary_match(subject: BitArray, pattern: BitArray) -> Dynamic

fn step(home: String, model: Model, op: Op) -> Model {
  case op {
    Patch(index, candidate, sent) ->
      patch_group(home, model, index, candidate, sent)
    // Providers are not raced, so the model knows profile z's key.
    Race(index, first, second) ->
      race_patches(home, model, index, first, second)
    Corrupt(index) -> {
      let name = pick(["config.json", "extensions.json", "picker.json"], index)
      case list.key_find(model.corrupt, name), read_file(home <> "/" <> name) {
        Error(Nil), Ok(good) -> {
          write(home, name, "{\"truncated")
          Model(..model, corrupt: [#(name, good), ..model.corrupt])
        }
        _, _ -> model
      }
    }
    Repair -> {
      list.each(model.corrupt, fn(saved) {
        let assert True = write_file(home <> "/" <> saved.0, saved.1) == ok()
      })
      Model(..model, corrupt: [])
    }
    Writable(writable) -> {
      let _ =
        change_mode(home, case writable {
          True -> 0o700
          False -> 0o500
        })
      Model(..model, writable:)
    }
  }
}

fn patch_group(
  home: String,
  model: Model,
  index: Int,
  candidate: Int,
  sent: Etag,
) -> Model {
  let group = pick(groups, index)
  let current = etag(home, group)
  let seen = dict.get(model.seen, group) |> result.unwrap([])
  let tag = case sent, current {
    Missing, _ -> ""
    Stale, Ok(now) ->
      list.find(seen, fn(old) { old != now }) |> result.unwrap("\"stale\"")
    Stale, Error(Nil) -> "\"stale\""
    Fresh, Ok(now) -> now
    Fresh, Error(Nil) -> "\"unreadable\""
  }
  let sent = case sent, current {
    Fresh, Error(Nil) -> Stale
    _, _ -> sent
  }
  let others =
    list.filter(groups, fn(other) { other != group })
    |> list.map(fn(other) { #(other, etag(home, other)) })
  let before = bytes(home)
  let revisions_before = revisions(home)
  let body = pick(candidates(group), candidate)
  let answer = patch(home, group, tag, body)
  judged(
    home,
    model,
    group,
    sent,
    current,
    answer,
    before,
    revisions_before,
    others,
  )
  let model = case answer, group {
    Ok(_), "providers" -> Model(..model, z: profile_z(model.z, body))
    _, _ -> model
  }
  keys(home, model, body)
  remember(home, model, group)
}

fn race_patches(
  home: String,
  model: Model,
  index: Int,
  first: Int,
  second: Int,
) -> Model {
  let group = pick(["ui", "models"], index)
  case etag(home, group), model.corrupt, model.writable {
    Ok(now), [], True -> {
      let start = revision(home, group)
      let answers = process.new_subject()
      list.each([first, second], fn(candidate) {
        process.spawn(fn() {
          process.send(
            answers,
            patch(home, group, now, pick(candidates(group), candidate)),
          )
        })
      })
      let assert Ok(_) = process.receive(answers, 10_000)
      let assert Ok(_) = process.receive(answers, 10_000)
      assert revision(home, group) - start <= 1
        as "two patches on one ETag both changed the group"
      remember(home, model, group)
    }
    _, _, _ -> model
  }
}

fn remember(home: String, model: Model, group: String) -> Model {
  case etag(home, group) {
    Ok(now) ->
      Model(
        ..model,
        seen: dict.upsert(model.seen, group, fn(seen) {
          [now, ..option.unwrap(seen, [])]
        }),
      )
    Error(Nil) -> model
  }
}

pub fn settings_groups_keep_their_contract_test_() -> albedo_property.Timed {
  use <- albedo_property.within(240)
  let ops = qcheck.generic_list(op(), qcheck.bounded_int(1, 25))
  albedo_property.run(120, ops, fn(ops) {
    use home <- with_home
    let _ =
      list.fold(ops, Model(dict.new(), [], True, None), fn(model, op) {
        step(home, model, op)
      })
    let _ = change_mode(home, 0o700)
    Nil
  })
}

// ---- files ------------------------------------------------------------------

fn with_home(run: fn(String) -> Nil) -> Nil {
  let home = scratch.directory("runtime-workspace-")
  write(home, "config.json", config)
  write(home, "creds.json", creds)
  write(home, "extensions.json", extensions)
  write(home, "capabilities.json", "{}")
  write(home, "picker.json", "{}")
  run(home)
  let _ = change_mode(home, 0o700)
  let _ = del_dir_r(home)
  Nil
}

fn write(home: String, file: String, text: String) -> Nil {
  let assert True = write_file(home <> "/" <> file, <<text:utf8>>) == ok()
  Nil
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

/// A profile's key is saved when given, kept when a later save omits it,
/// and removed by null or with its profile; it lives in creds.json, never
/// config.json.
pub fn a_profile_key_is_saved_kept_and_removed_test() -> Nil {
  list.each([[7, 8, 9, 3], [7, 3, 2]], key_sequence)
}

fn key_sequence(sequence: List(Int)) -> Nil {
  use home <- with_home
  let model = Model(dict.new(), [], True, None)
  let candidates = candidates("providers")
  list.fold(sequence, model, fn(model, index) {
    let body = pick(candidates, index)
    let assert Ok(now) = etag(home, "providers")
    let answer = patch(home, "providers", now, body)
    let assert Ok(_) = answer as { body <> ": " <> string.inspect(answer) }
    let model = Model(..model, z: profile_z(model.z, body))
    keys(home, model, body)
    model
  })
  Nil
}

/// A config.json from before profiles (one flat provider) reads as the
/// profile `default`, with its key, and a later save keeps it, its unknown
/// fields, and its key out of every projection. The fixture keeps the old
/// shape; never regenerate it from current code.
pub fn a_legacy_flat_provider_survives_a_save_test() -> Nil {
  use home <- with_home
  let assert Ok(legacy) =
    read_file("test/fixtures/settings/legacy-flat-config.json")
  let assert True = write_file(home <> "/config.json", legacy) == ok()
  write(home, "creds.json", "{}")
  let has_key = fn() {
    let assert Ok(settings.GroupSnapshot(value, Some(etag))) =
      settings.observe_group(home, Some(settings.Providers), [], None, fn(_) {
        True
      })
    assert !string.contains(albedo_json.encode(value), "legacy-secret")
    #(
      decode.run(
        value,
        decode.at(["profiles", "default", "has_key"], decode.bool),
      ),
      etag,
    )
  }
  let #(key, etag) = has_key()
  assert key == Ok(True)
  let assert Ok(_) =
    patch(home, "providers", etag, pick(candidates("providers"), 2))
  let #(key, _) = has_key()
  assert key == Ok(True)
  assert field(home, "config.json", ["custom"], decode.string) == Ok("keep")
  let assert Ok(config) = read_file(home <> "/config.json")
  assert !bit_contains(config, <<"legacy-secret":utf8>>)
    || field(home, "config.json", ["apiKey"], decode.string)
    == Ok("legacy-secret")
}

/// A document that no longer parses, or parses to the wrong shape, refuses
/// a patch made with the ETag read before it broke, and keeps its bytes for
/// a person to repair.
pub fn a_broken_document_refuses_saves_and_keeps_its_bytes_test() -> Nil {
  [
    #("picker.json", "ui", "{\"tools\": true}", "{\"tools\": \"yes\"}"),
    #(
      "config.json",
      "providers",
      pick(candidates("providers"), 2),
      "{\"providers\": []}",
    ),
    #(
      "extensions.json",
      "models",
      "{\"raised_caps\": {\"m2\": true}}",
      "{\"raisedCaps\": []}",
    ),
  ]
  |> list.each(fn(case_) {
    let #(name, group, body, shaped) = case_
    list.each(["{\"broken\":", shaped], fn(content) {
      use home <- with_home
      let assert Ok(now) = etag(home, group)
      write(home, name, content)
      let before = bytes(home)
      let assert Error(_) = patch(home, group, now, body)
        as { name <> " " <> content }
      assert bytes(home) == before
    })
  })
}

/// Each malformed profile answers 400 and leaves every document as it was.
pub fn a_malformed_profile_changes_nothing_test() -> Nil {
  let base =
    "\"extension\": \"bedrock\", \"model\": \"f\", \"protocol\": \"chat_completions\""
  [
    "[]",
    "{}",
    "{\"extension\": \"bedrock\", \"model\": \"\", \"protocol\": \"chat_completions\"}",
    "{\"extension\": \"bedrock\", \"model\": \"f\\u0000g\", \"protocol\": \"chat_completions\"}",
    "{\"extension\": \"bedrock\", \"model\": \"f\", \"protocol\": \"wrong\"}",
    "{\"extension\": \"\", \"model\": \"f\", \"protocol\": \"chat_completions\"}",
    "{" <> base <> ", \"endpoint\": \"file:///tmp/model\"}",
    "{" <> base <> ", \"endpoint\": \"https://user@example.com\"}",
    "{" <> base <> ", \"endpoint\": \"https://example.com?bad\"}",
    "{" <> base <> ", \"endpoint\": \"https://example.com:invalid\"}",
    "{" <> base <> ", \"api_key\": \"secret\\nkey\"}",
    "{" <> base <> ", \"image_edge\": 0}",
    "{" <> base <> ", \"ignored\": \"unexpected\"}",
  ]
  |> list.each(fn(profile) {
    use home <- with_home
    let assert Ok(now) = etag(home, "providers")
    let before = bytes(home)
    let answer =
      patch(
        home,
        "providers",
        now,
        "{\"profiles\": {\"q\": " <> profile <> "}}",
      )
    let assert Error(#(400, _, _)) = answer
      as { profile <> ": " <> string.inspect(answer) }
    assert bytes(home) == before
  })
}

/// A group publication interrupted after its record (the committed bytes of
/// a `{settings_group, 1, Documents}` record) is finished by the next reader.
/// While a document cannot be written, every read answers 503 naming the
/// failed step, rather than crashing on it; once it can, the read publishes
/// the documents and removes the record. Never regenerate the fixture: it is
/// the record format older daemons left.
pub fn an_interrupted_publication_is_finished_by_the_next_read_test() -> Nil {
  use home <- with_home
  let assert Ok(record) = read_file("test/fixtures/settings/stuck-recovery.etf")
  let journal = home <> "/.settings-recovery"
  let assert True = write_file(journal, record) == ok()
  let _ = change_mode(journal, 0o600)
  let _ = file_delete(home <> "/picker.json")
  let assert True = make_dir(home <> "/picker.json") == ok()
  let assert Error(#(503, "settings_unavailable", detail)) =
    settings.observe_group(home, Some(settings.UI), [], None, fn(_) { True })
  assert string.contains(detail, "write picker.json failed (") as detail
  assert read_file(journal) == Ok(record)
  let _ = del_dir_r(home <> "/picker.json")
  let assert Ok(_) =
    settings.observe_group(home, Some(settings.UI), [], None, fn(_) { True })
  assert result.is_error(read_file(journal))
  assert field(home, "picker.json", ["thinking"], decode.bool) == Ok(False)
  assert revision(home, "ui") == 1
}

/// Regression: a patch that changed no document skipped `commit_defaults`.
/// A disable whose publication to SQLite failed was saved anyway, and
/// repeating it answered success while deliveries stayed on. Every
/// `extensions` patch publishes its defaults, also one that saves nothing.
pub fn an_unchanged_extensions_patch_still_publishes_its_defaults_test() -> Nil {
  use home <- with_home
  let published = process.new_subject()
  let disable = fn() {
    let assert Ok(etag) = etag(home, "extensions")
    let assert Ok(value) =
      albedo_json.decode(<<"{\"defaults\":{\"skills\":false}}":utf8>>)
    settings.patch_group(
      home,
      settings.Extensions,
      etag,
      value,
      [],
      [],
      fn(_) { Ok(dict.new()) },
      fn(current, changes) {
        Ok(
          list.fold(changes, dict.from_list(current), fn(chosen, change) {
            case change.1 {
              Some(value) -> dict.insert(chosen, change.0, value)
              None -> dict.delete(chosen, change.0)
            }
          })
          |> dict.to_list,
        )
      },
      fn(choices, save) {
        process.send(published, choices)
        save()
      },
      [],
      None,
      key_environment.empty(),
      fn(_) { True },
    )
  }
  let assert Ok(_) = disable()
  let assert Ok(first) = process.receive(published, 0)
  assert dict.get(first, "skills") == Ok(False)
  let assert Ok(_) = disable()
  assert process.receive(published, 0) == Ok(first)
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "delete")
fn file_delete(path: String) -> Dynamic
