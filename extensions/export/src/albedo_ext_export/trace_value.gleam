//// The values a trace row holds. A value marks which of its strings are free
//// text, which the redaction scans, and which are the trace's own structure
//// (event types, positions, call ids), which it keeps.

import albedo_bytes/scalars
import albedo_json
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None}
import gleam/result
import gleam/string

pub type Value {
  /// Free text: scanned and redacted.
  Text(String)
  /// The trace's own structure: kept as it is.
  Fixed(String)
  /// A number or boolean, kept as it is.
  Literal(Dynamic)
  Null
  /// A number a person or model wrote, such as in tool arguments: its JSON
  /// text is scanned, and a number with a finding becomes the redacted
  /// string, which changes its type.
  Numeric(Dynamic)
  Items(List(Value))
  /// Members in order. A key a person or model wrote is `Text`.
  Members(List(#(Value, Value)))
}

/// The largest string sent to the redaction worker. A longer one is left
/// out of the trace and reported as an `oversized_text` omission.
pub const text_limit = 8_388_608

/// The deepest nesting a structured value keeps. A deeper document stays
/// whole as plain text, which is scanned like any other.
const depth_limit = 64

/// `text` as a JSON value when it is a JSON object or array, read strictly:
/// a duplicate key, trailing text, or nesting past `depth_limit` keeps it
/// as plain text, so nothing is lost. Object members are sorted by key.
pub fn structured(text: String) -> Option(Value) {
  case string.trim_start(text) {
    "{" <> _ | "[" <> _ ->
      case albedo_json.decode(<<text:utf8>>) {
        Ok(value) -> from_dynamic(value, 0) |> option.from_result
        Error(_) -> None
      }
    _ -> None
  }
}

fn from_dynamic(value: Dynamic, depth: Int) -> Result(Value, Nil) {
  use <- bool.guard(depth > depth_limit, Error(Nil))
  let list = decode.run(value, decode.list(decode.dynamic))
  let object = decode.run(value, decode.dict(decode.string, decode.dynamic))
  case decode.run(value, decode.string), list, object {
    Ok(text), _, _ -> Ok(Text(text))
    _, Ok(items), _ ->
      list.try_map(items, from_dynamic(_, depth + 1)) |> result.map(Items)
    _, _, Ok(fields) ->
      dict.to_list(fields)
      |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
      |> list.try_map(fn(field) {
        from_dynamic(field.1, depth + 1)
        |> result.map(fn(inner) { #(Text(field.0), inner) })
      })
      |> result.map(Members)
    _, _, _ -> Ok(scalar(value))
  }
}

fn scalar(value: Dynamic) -> Value {
  let number =
    result.is_ok(decode.run(value, decode.int))
    || result.is_ok(decode.run(value, decode.float))
  use <- bool.guard(number, Numeric(value))
  Literal(value)
}

/// A number's JSON text, as the trace writes it.
fn numeric_text(value: Dynamic) -> String {
  albedo_json.encode(value)
}

/// `value` with every free-text string longer than `text_limit` bytes left
/// out, and the JSON Pointer of each, in walk order.
pub fn bound(value: Value) -> #(Value, List(String)) {
  let #(value, paths) = bound_value(value, "", [])
  #(value, list.reverse(paths))
}

fn bound_value(
  value: Value,
  path: String,
  paths: List(String),
) -> #(Value, List(String)) {
  case value {
    Text(text) ->
      case string.code_unit_size(text) > text_limit {
        True -> #(Null, [path, ..paths])
        False -> #(value, paths)
      }
    Fixed(_) | Literal(_) | Numeric(_) | Null -> #(value, paths)
    Items(items) -> {
      let #(items, paths, _) =
        list.fold(items, #([], paths, 0), fn(state, item) {
          let #(done, paths, index) = state
          let #(item, paths) =
            bound_value(item, path <> "/" <> int.to_string(index), paths)
          #([item, ..done], paths, index + 1)
        })
      #(Items(list.reverse(items)), paths)
    }
    Members(members) -> {
      let #(members, paths) =
        list.fold(members, #([], paths), fn(state, member) {
          bound_member(member, path, state)
        })
      #(Members(list.reverse(members)), paths)
    }
  }
}

fn bound_member(
  member: #(Value, Value),
  path: String,
  state: #(List(#(Value, Value)), List(String)),
) -> #(List(#(Value, Value)), List(String)) {
  let #(done, paths) = state
  let #(key, inner) = member
  let name = key_name(key)
  case key, string.code_unit_size(name) > text_limit {
    Text(_), True -> #(done, [path <> "/~key", ..paths])
    _, _ -> {
      let #(inner, paths) =
        bound_value(inner, path <> "/" <> pointer_token(name), paths)
      #([#(key, inner), ..done], paths)
    }
  }
}

fn key_name(key: Value) -> String {
  case key {
    Text(name) | Fixed(name) -> name
    _ -> ""
  }
}

/// One JSON Pointer reference token.
fn pointer_token(name: String) -> String {
  name |> string.replace("~", "~0") |> string.replace("/", "~1")
}

/// The free-text strings of `value`, in walk order: object keys before
/// their values.
pub fn texts(value: Value) -> List(String) {
  texts_loop(value, []) |> list.reverse
}

fn texts_loop(value: Value, acc: List(String)) -> List(String) {
  case value {
    Text(text) -> [text, ..acc]
    Numeric(number) -> [numeric_text(number), ..acc]
    Fixed(_) | Literal(_) | Null -> acc
    Items(items) ->
      list.fold(items, acc, fn(acc, item) { texts_loop(item, acc) })
    Members(members) ->
      list.fold(members, acc, fn(acc, member) {
        texts_loop(member.1, texts_loop(member.0, acc))
      })
  }
}

/// The total length, in Unicode scalars, of the free text in `value`.
pub fn text_scalars(value: Value) -> Int {
  texts(value)
  |> list.fold(0, fn(sum, text) { sum + scalars.length(text) })
}

/// One replaced string and where it sits in the rebuilt row.
pub type Placed {
  Placed(path: String, key: Bool, index: Int)
}

/// Why a rebuild failed.
pub type RebuildError {
  /// Two keys of one object became the same.
  Collision
  /// The replacements did not match the strings walked.
  Mismatch
}

/// `value` with its free-text strings replaced, in walk order, by
/// `replacements`, and where each one landed: its JSON Pointer, computed
/// with the replaced keys, whether it is a key, and its index in walk
/// order.
pub fn rebuild(
  value: Value,
  replacements: List(String),
) -> Result(#(Value, List(Placed)), RebuildError) {
  use #(value, state) <- result.try(rebuild_loop(
    value,
    "",
    Rebuild(rest: replacements, placed: [], index: 0),
  ))
  case state.rest {
    [] -> Ok(#(value, list.reverse(state.placed)))
    _ -> Error(Mismatch)
  }
}

/// The strings a rebuild has left, and where it put the ones before.
type Rebuild {
  Rebuild(rest: List(String), placed: List(Placed), index: Int)
}

fn place(
  state: Rebuild,
  path: String,
  key: Bool,
) -> Result(#(String, Rebuild), RebuildError) {
  case state.rest {
    [] -> Error(Mismatch)
    [text, ..rest] -> {
      let placed = [Placed(path, key, state.index), ..state.placed]
      Ok(#(text, Rebuild(rest:, placed:, index: state.index + 1)))
    }
  }
}

fn rebuild_loop(
  value: Value,
  path: String,
  state: Rebuild,
) -> Result(#(Value, Rebuild), RebuildError) {
  case value {
    Fixed(_) | Literal(_) | Null -> Ok(#(value, state))
    Text(_) -> {
      use #(text, state) <- result.map(place(state, path, False))
      #(Text(text), state)
    }
    Numeric(number) -> {
      use #(text, state) <- result.map(place(state, path, False))
      use <- bool.guard(text == numeric_text(number), #(value, state))
      #(Text(text), state)
    }
    Items(items) -> {
      use #(done, state, _) <- result.map(
        list.try_fold(items, #([], state, 0), fn(acc, item) {
          let #(done, state, position) = acc
          use #(item, state) <- result.map(rebuild_loop(
            item,
            path <> "/" <> int.to_string(position),
            state,
          ))
          #([item, ..done], state, position + 1)
        }),
      )
      #(Items(list.reverse(done)), state)
    }
    Members(members) -> {
      use #(done, state) <- result.try(
        list.try_fold(members, #([], state), fn(acc, member) {
          let #(done, state) = acc
          use #(member, state) <- result.map(rebuild_member(member, path, state))
          #([member, ..done], state)
        }),
      )
      let names = list.map(done, fn(member) { key_name(member.0) })
      let distinct = list.length(list.unique(names)) == list.length(names)
      use <- bool.guard(!distinct, Error(Collision))
      Ok(#(Members(list.reverse(done)), state))
    }
  }
}

fn rebuild_member(
  member: #(Value, Value),
  path: String,
  state: Rebuild,
) -> Result(#(#(Value, Value), Rebuild), RebuildError) {
  let #(key, inner) = member
  use #(key, name, state) <- result.try(case key, state.rest {
    Text(_), [name, ..] -> {
      use #(name, state) <- result.map(place(
        state,
        path <> "/" <> pointer_token(name),
        True,
      ))
      #(Text(name), name, state)
    }
    Fixed(name), _ -> Ok(#(key, name, state))
    _, _ -> Error(Mismatch)
  })
  use #(inner, state) <- result.map(rebuild_loop(
    inner,
    path <> "/" <> pointer_token(name),
    state,
  ))
  #(#(key, inner), state)
}

/// The value as trace JSON.
pub fn to_json(value: Value) -> json.Json {
  case value {
    Text(text) | Fixed(text) -> json.string(text)
    Literal(literal) | Numeric(literal) -> albedo_json.to_json(literal)
    Null -> json.null()
    Items(items) -> json.preprocessed_array(list.map(items, to_json))
    Members(members) ->
      json.object(
        list.map(members, fn(member) {
          let name = case member.0 {
            Text(name) | Fixed(name) -> name
            _ -> ""
          }
          #(name, to_json(member.1))
        }),
      )
  }
}

/// The staging form of a value: tagged, so a staged row decodes back to the
/// same free-text and structural strings.
pub fn to_staging(value: Value) -> json.Json {
  case value {
    Text(text) -> json.preprocessed_array([json.string("t"), json.string(text)])
    Fixed(text) ->
      json.preprocessed_array([json.string("f"), json.string(text)])
    Literal(literal) ->
      json.preprocessed_array([json.string("v"), albedo_json.to_json(literal)])
    Numeric(number) ->
      json.preprocessed_array([json.string("n"), albedo_json.to_json(number)])
    Null -> json.preprocessed_array([json.string("z")])
    Items(items) ->
      json.preprocessed_array([
        json.string("l"),
        json.preprocessed_array(list.map(items, to_staging)),
      ])
    Members(members) ->
      json.preprocessed_array([
        json.string("o"),
        json.preprocessed_array(
          list.map(members, fn(member) {
            json.preprocessed_array([to_staging(member.0), to_staging(member.1)])
          }),
        ),
      ])
  }
}

pub fn staging_decoder() -> decode.Decoder(Value) {
  use <- decode.recursive
  use tag <- decode.field(0, decode.string)
  case tag {
    "t" ->
      decode.field(1, decode.string, fn(text) { decode.success(Text(text)) })
    "f" ->
      decode.field(1, decode.string, fn(text) { decode.success(Fixed(text)) })
    "v" ->
      decode.field(1, decode.dynamic, fn(value) {
        decode.success(Literal(value))
      })
    "z" -> decode.success(Null)
    "n" ->
      decode.field(1, decode.dynamic, fn(value) {
        decode.success(Numeric(value))
      })
    "l" ->
      decode.field(1, decode.list(staging_decoder()), fn(items) {
        decode.success(Items(items))
      })
    "o" ->
      decode.field(
        1,
        decode.list({
          use key <- decode.field(0, staging_decoder())
          use inner <- decode.field(1, staging_decoder())
          decode.success(#(key, inner))
        }),
        fn(members) { decode.success(Members(members)) },
      )
    _ -> decode.failure(Fixed(""), "staged value")
  }
}
