//// The saved key accounts behind `/auth/keys`, under generated histories of
//// creates, replays, renames and removals, with a profile rotating through
//// some of them and a hand-edited row beside them (auth.md "Key accounts").
//// The defects: a replayed create not idempotent or a changed one accepted,
//// one key saved twice under two ids, a rename or removal reaching another
//// account, a removed account left in a profile's rotation (or an empty
//// rotation left behind), and a malformed row hiding the valid ones. A map
//// of what was saved is the model.

import albedo_property
import albedo_sdk/auth_accounts
import albedo_sdk/key_environment
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

const ids = [
  "0190a000-0000-7000-8000-000000000001", "0190a000-0000-7000-8000-000000000002",
  "0190a000-0000-7000-8000-000000000003",
]

type Saved {
  Saved(provider: String, endpoint: String, key: String, label: String)
}

type Op {
  Put(
    id: String,
    provider: String,
    endpoint: String,
    key: String,
    label: String,
  )
  Rename(id: String, label: String)
  Remove(id: String)
}

type Model {
  Model(saved: Dict(String, Saved), rotation: Option(List(String)))
}

pub fn the_key_store_follows_a_map_of_what_was_saved_test_() -> albedo_property.Timed {
  use <- albedo_property.within(3600)
  use #(ops, rotation) <- albedo_property.run(
    150,
    qcheck.tuple2(
      qcheck.generic_list(op(), qcheck.bounded_int(1, 12)),
      qcheck.generic_list(id(), qcheck.bounded_int(1, 3)),
    ),
  )
  use home <- scratch
  let rotation = list.unique(rotation)
  write(
    home,
    "config.json",
    "{\"accountsVersion\":2,\"providers\":{\"rotating\":{\"extension\":\"openai\",\"model\":\"m\",\"protocol\":\"chat_completions\",\"accountIds\":"
      <> json.to_string(json.array(rotation, json.string))
      <> "}}}",
  )
  // A hand-edited row: no id, a key that is not text.
  write(
    home,
    "creds.json",
    "{\"accounts\":{\"openai\":[{\"type\":\"key\",\"apiKey\":[107,49],\"label\":7}]}}",
  )
  let _ =
    list.fold(ops, Model(dict.new(), Some(rotation)), fn(model, op) {
      let #(model, outcome) = expected(model, op)
      let actual = apply(home, op)
      assert actual == outcome as { "operation " <> string.inspect(op) }
      check(home, model)
      model
    })
  Nil
}

/// What the model says `op` answers, and the model after it.
fn expected(model: Model, op: Op) -> #(Model, Result(Bool, Int)) {
  case op {
    Put(id, provider, endpoint, key, label) -> {
      expected_put(model, id, provider, endpoint, key, label)
    }
    Rename(id, label) ->
      case dict.get(model.saved, id) {
        Error(Nil) -> #(model, Error(404))
        Ok(saved) -> #(
          Model(
            ..model,
            saved: dict.insert(model.saved, id, Saved(..saved, label:)),
          ),
          Ok(False),
        )
      }
    Remove(id) ->
      case dict.has_key(model.saved, id) {
        False -> #(model, Error(404))
        True -> {
          let rotation =
            option.then(model.rotation, fn(ids) {
              case list.filter(ids, fn(other) { other != id }) {
                [] -> None
                kept -> Some(kept)
              }
            })
          #(Model(dict.delete(model.saved, id), rotation), Ok(False))
        }
      }
  }
}

fn expected_put(
  model: Model,
  id: String,
  provider: String,
  endpoint: String,
  key: String,
  label: String,
) -> #(Model, Result(Bool, Int)) {
  let wanted = Saved(provider, endpoint, key, label)
  case dict.get(model.saved, id) {
    Ok(found) if found == wanted -> #(model, Ok(False))
    Ok(_) -> #(model, Error(409))
    Error(Nil) -> {
      let twin =
        dict.values(model.saved)
        |> list.any(fn(saved) {
          saved.provider == provider
          && saved.endpoint == endpoint
          && saved.key == key
        })
      case twin {
        True -> #(model, Error(409))
        False -> #(
          Model(..model, saved: dict.insert(model.saved, id, wanted)),
          Ok(True),
        )
      }
    }
  }
}

fn apply(home: String, op: Op) -> Result(Bool, Int) {
  let status = fn(failure: auth_accounts.Failure) { failure.0 }
  case op {
    Put(id, provider, endpoint, key, label) ->
      auth_accounts.put_key(home, provider, id, endpoint, key, label)
      |> result.map(fn(pair) { pair.0 })
      |> result.map_error(status)
    Rename(id, label) ->
      auth_accounts.rename_account(home, [], id, label, key_environment.empty())
      |> result.replace(False)
      |> result.map_error(status)
    Remove(id) ->
      auth_accounts.remove_account(home, [], id, key_environment.empty())
      |> result.replace(False)
      |> result.map_error(status)
  }
}

/// The saved key rows and the profile's rotation match the model, and the
/// hand-edited row is still there.
fn check(home: String, model: Model) -> Nil {
  let creds = read(home, "creds.json")
  let rows =
    ["openai", "mistral"]
    |> list.flat_map(fn(store) {
      decode.run(
        creds,
        decode.at(["accounts", store], decode.list(decode.dynamic)),
      )
      |> result.lazy_or(fn() {
        decode.run(creds, decode.at(["accounts", store], decode.dynamic))
        |> result.map(list.wrap)
      })
      |> result.unwrap([])
      |> list.map(fn(row) { #(store, row) })
    })
  let identified =
    list.filter_map(rows, fn(entry) {
      let #(store, row) = entry
      use id <- result.map(decode.run(
        row,
        decode.at(["_albedo_account_id"], decode.string),
      ))
      #(
        id,
        Saved(
          store,
          text(row, "endpoint"),
          text(row, "apiKey"),
          text(row, "label"),
        ),
      )
    })
  assert list.length(identified)
    == list.length(list.unique(list.map(identified, fn(e) { e.0 })))
    as "an id is saved twice"
  assert dict.from_list(identified) == model.saved
  assert list.any(rows, fn(entry) {
    result.is_error(decode.run(
      entry.1,
      decode.at(["_albedo_account_id"], decode.string),
    ))
  })
    as "the hand-edited row was lost"
  let config = read(home, "config.json")
  let rotation =
    decode.run(
      config,
      decode.at(
        ["providers", "rotating", "accountIds"],
        decode.list(decode.string),
      ),
    )
    |> option.from_result
  assert rotation == model.rotation
}

fn text(row: Dynamic, field: String) -> String {
  decode.run(row, decode.at([field], decode.string)) |> result.unwrap("")
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      4,
      qcheck.map5(
        id(),
        one_of(["openai", "mistral"]),
        one_of(["https://a.example/v1", "https://b.example/v1"]),
        one_of(["key-1", "key-2"]),
        one_of(["first", "second"]),
        Put,
      ),
    ),
    [
      #(2, qcheck.map2(id(), one_of(["renamed", "first"]), Rename)),
      #(2, qcheck.map(id(), Remove)),
    ],
  )
}

fn id() -> Generator(String) {
  one_of(ids)
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

// ---- homes ------------------------------------------------------------------

fn scratch(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-key-store-test-"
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
