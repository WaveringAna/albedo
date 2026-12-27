//// Field reads over objects `json.parse` produced, without the per-field
//// bookkeeping of `gleam/dynamic/decode`. Each returns `Error(Nil)` for any
//// shape its decoder equivalent would not take as is, so a caller reads the
//// common shape here and falls back to that decoder, which owns the verdict.
////
//// The parser's objects are Erlang maps with string keys, so a read is one
//// map lookup and one runtime type test. Its strings are already valid UTF-8.

import albedo_bytes/term
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

/// A parsed event and its `type` string, as
/// `decode.field("type", decode.string)` reads it.
pub fn event(data: String) -> Result(#(String, Dynamic), Nil) {
  case json.parse(data, decode.dynamic) {
    Ok(event) ->
      case string(event, "type") {
        Ok(kind) -> Ok(#(kind, event))
        Error(Nil) -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

/// `decode.field(key, decode.string)`.
pub fn string(object: Dynamic, key: String) -> Result(String, Nil) {
  typed(object, key, is_binary)
}

/// `decode.at(path, decode.string)`.
pub fn string_at(object: Dynamic, path: List(String)) -> Result(String, Nil) {
  case path {
    [] ->
      case is_binary(object) {
        True -> Ok(coerce(object))
        False -> Error(Nil)
      }
    [key, ..path] ->
      case get(object, key) {
        Ok(value) -> string_at(value, path)
        Error(Nil) -> Error(Nil)
      }
  }
}

/// `decode.field(key, decode.int)`.
pub fn int(object: Dynamic, key: String) -> Result(Int, Nil) {
  typed(object, key, is_integer)
}

/// `decode.optional_field(key, default, decode.int)`.
pub fn int_or(object: Dynamic, key: String, default: Int) -> Result(Int, Nil) {
  field_or(object, key, is_integer, default)
}

/// `decode.optional_field(key, None, decode.optional(decode.string))`.
pub fn optional_string(
  object: Dynamic,
  key: String,
) -> Result(Option(String), Nil) {
  optional(object, key, is_binary)
}

/// `decode.optional_field(key, None, decode.optional(decode.int))`.
pub fn optional_int(object: Dynamic, key: String) -> Result(Option(Int), Nil) {
  optional(object, key, is_integer)
}

/// The elements of a list field.
pub fn list(object: Dynamic, key: String) -> Result(List(Dynamic), Nil) {
  typed(object, key, is_list)
}

/// An object field.
pub fn object(object: Dynamic, key: String) -> Result(Dynamic, Nil) {
  typed(object, key, is_map)
}

/// Whether a field is absent or null.
pub fn missing(object: Dynamic, key: String) -> Bool {
  case get(object, key) {
    Ok(value) -> value == term.json_null()
    Error(Nil) -> True
  }
}

/// Whether `object` is an object whose fields outside `keys` are all null
/// or empty lists.
pub fn empty_except(object: Dynamic, keys: List(String)) -> Bool {
  is_map(object)
  && dict.fold(as_dict(object), True, fn(empty, key, value) {
    case value == term.json_null() || value == dynamic.list([]) {
      True -> empty
      False -> empty && list.contains(keys, key)
    }
  })
}

/// `next()` when `condition` holds, else Error(Nil): a field reader's guard.
pub fn require(
  condition: Bool,
  next: fn() -> Result(a, Nil),
) -> Result(a, Nil) {
  use <- bool.guard(when: !condition, return: Error(Nil))
  next()
}

/// Whether `object` is an object without `key`; a null field is present.
pub fn absent(object: Dynamic, key: String) -> Bool {
  is_map(object) && !is_map_key(key, object)
}

/// `decode.optional_field(key, default, decode.string)`.
pub fn string_or(
  object: Dynamic,
  key: String,
  default: String,
) -> Result(String, Nil) {
  field_or(object, key, is_binary, default)
}

/// `decode.optional_field(key, default, decode.bool)`.
pub fn bool_or(
  object: Dynamic,
  key: String,
  default: Bool,
) -> Result(Bool, Nil) {
  field_or(object, key, is_boolean, default)
}

/// The elements of a list field, or none when it is absent.
pub fn list_or_empty(
  object: Dynamic,
  key: String,
) -> Result(List(Dynamic), Nil) {
  field_or(object, key, is_list, [])
}

/// A string field as an option that is None only when the key is absent:
/// `decode.optional_field(key, None, decode.map(decode.string, Some))`.
pub fn present_string(
  object: Dynamic,
  key: String,
) -> Result(Option(String), Nil) {
  present(object, key, is_binary)
}

/// An int field as an option that is None only when the key is absent.
pub fn present_int(object: Dynamic, key: String) -> Result(Option(Int), Nil) {
  present(object, key, is_integer)
}

/// An object field as an option that is None only when the key is absent.
pub fn present_object(
  object: Dynamic,
  key: String,
) -> Result(Option(Dynamic), Nil) {
  present(object, key, is_map)
}

/// The object's fields when every key is a string, keeping the original map
/// and values. Anything else is an empty error.
pub fn object_fields(
  value: Dynamic,
) -> Result(Dict(String, Dynamic), Dict(String, Dynamic)) {
  let keys = fn() {
    let map: Dict(Dynamic, Dynamic) = coerce(value)
    dict.keys(map)
  }
  case is_map(value) && list.all(keys(), is_binary) {
    True -> Ok(coerce(value))
    False -> Error(dict.new())
  }
}

/// Insert or replace one field. Reject non-objects and non-string keys.
pub fn put(
  object: Dynamic,
  key: String,
  value: Dynamic,
) -> Result(Dynamic, Nil) {
  case object_fields(object) {
    Ok(map) -> Ok(term.to_dynamic(dict.insert(map, key, value)))
    Error(_) -> Error(Nil)
  }
}

// The decoder's map holds string keys; any other key is never looked up.
fn get(object: Dynamic, key: String) -> Result(Dynamic, Nil) {
  use <- bool.guard(when: !is_map(object), return: Error(Nil))
  dict.get(as_dict(object), key)
}

fn typed(
  object: Dynamic,
  key: String,
  is_kind: fn(Dynamic) -> Bool,
) -> Result(a, Nil) {
  case get(object, key) {
    Ok(value) ->
      case is_kind(value) {
        True -> Ok(coerce(value))
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

// A field of a kind, or `default` when the object has no such key; null is a
// value of no kind.
fn field_or(
  object: Dynamic,
  key: String,
  is_kind: fn(Dynamic) -> Bool,
  default: a,
) -> Result(a, Nil) {
  use <- bool.guard(when: !is_map(object), return: Error(Nil))
  case dict.get(as_dict(object), key) {
    Error(Nil) -> Ok(default)
    Ok(value) ->
      case is_kind(value) {
        True -> Ok(coerce(value))
        False -> Error(Nil)
      }
  }
}

// A field of a kind as an option: None when the object has no such key.
fn present(
  object: Dynamic,
  key: String,
  is_kind: fn(Dynamic) -> Bool,
) -> Result(Option(a), Nil) {
  use <- bool.guard(when: !is_map(object), return: Error(Nil))
  case dict.get(as_dict(object), key) {
    Error(Nil) -> Ok(None)
    Ok(value) ->
      case is_kind(value) {
        True -> Ok(Some(coerce(value)))
        False -> Error(Nil)
      }
  }
}

// An absent or null field is None.
fn optional(
  object: Dynamic,
  key: String,
  is_kind: fn(Dynamic) -> Bool,
) -> Result(Option(a), Nil) {
  use <- bool.guard(when: !is_map(object), return: Error(Nil))
  case dict.get(as_dict(object), key) {
    Error(Nil) -> Ok(None)
    Ok(value) ->
      case value == term.json_null(), is_kind(value) {
        True, _ -> Ok(None)
        False, True -> Ok(Some(coerce(value)))
        False, False -> Error(Nil)
      }
  }
}

fn as_dict(object: Dynamic) -> Dict(String, Dynamic) {
  coerce(object)
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "is_binary")
fn is_binary(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_integer")
fn is_integer(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_boolean")
fn is_boolean(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_map_key")
fn is_map_key(key: String, map: Dynamic) -> Bool
