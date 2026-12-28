//// JSON through OTP's `json` module, for input that must be exactly one JSON
//// value: `decode` refuses an object that names a key twice and a value
//// followed by anything but whitespace, which `gleam/json` accepts. `encode`
//// and `to_json` write a native term, such as a decoded value, as JSON.
////
//// A decoded object is a map with string keys, an array a list, a string a
//// binary, `true` and `false` booleans, and `null` the atom `null`.

import albedo_bytes/term
import albedo_protect
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/json

/// Why `decode` refused its input.
pub type DecodeError {
  /// The input does not start with a complete JSON value.
  Invalid
  /// A JSON value is followed by more than whitespace.
  TrailingContent
  /// An object names the same key twice.
  DuplicateKey
}

/// The one JSON value in `bytes`, surrounded by whitespace at most.
pub fn decode(bytes: BitArray) -> Result(Dynamic, DecodeError) {
  decode_using(bytes, decoders())
}

/// Decode one value with a caller-supplied conversion for float tokens.
/// OTP checks the number syntax first and supplies a decimal point even
/// when the input uses an integral mantissa with an exponent.
pub fn decode_with_float(
  bytes: BitArray,
  convert: fn(String) -> Dynamic,
) -> Result(Dynamic, DecodeError) {
  decode_using(bytes, dict.insert(decoders(), Float, term.to_dynamic(convert)))
}

fn decode_using(
  bytes: BitArray,
  callbacks: Dict(Callback, Dynamic),
) -> Result(Dynamic, DecodeError) {
  let decoded =
    albedo_protect.rescue(fn() {
      let #(value, _, rest) = otp_decode(bytes, Nil, callbacks)
      #(value, trim(rest))
    })
  case decoded {
    Ok(#(value, <<>>)) -> Ok(value)
    Ok(_) -> Error(TrailingContent)
    Error(crash) ->
      case crash.reason == term.to_dynamic(DuplicateKey) {
        True -> Error(DuplicateKey)
        False -> Error(Invalid)
      }
  }
}

/// `value` as JSON text.
pub fn encode(value: Dynamic) -> String {
  iolist_to_binary(otp_encode(value))
}

/// `value` as a `gleam/json` value, so it can sit inside one built there.
pub fn to_json(value: Dynamic) -> json.Json {
  // gleam/json keeps encoded JSON as iodata, so encoded text is one already.
  as_json(encode(value))
}

/// The callbacks `json:decode/3` builds objects with. Pushing a key the
/// object already holds raises `duplicate_key`, which ends the decode.
fn decoders() -> Dict(Callback, Dynamic) {
  dict.from_list([
    #(ObjectStart, term.to_dynamic(fn(_) { dict.new() })),
    #(
      ObjectPush,
      term.to_dynamic(
        fn(key: String, value: Dynamic, object: Dict(String, Dynamic)) {
          case dict.has_key(object, key) {
            True -> error(DuplicateKey)
            False -> dict.insert(object, key, value)
          }
        },
      ),
    ),
    #(
      ObjectFinish,
      term.to_dynamic(fn(object: Dict(String, Dynamic), parent: Dynamic) {
        #(object, parent)
      }),
    ),
  ])
}

type Callback {
  Float
  ObjectStart
  ObjectPush
  ObjectFinish
}

@external(erlang, "json", "decode")
fn otp_decode(
  bytes: BitArray,
  accumulator: Nil,
  decoders: Dict(Callback, Dynamic),
) -> #(Dynamic, Nil, BitArray)

@external(erlang, "json", "encode")
fn otp_encode(value: Dynamic) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> String

/// `string:trim/1`, which strips leading and trailing whitespace.
@external(erlang, "string", "trim")
fn trim(bytes: BitArray) -> BitArray

@external(erlang, "erlang", "error")
fn error(reason: DecodeError) -> a

@external(erlang, "gleam_stdlib", "identity")
fn as_json(encoded: String) -> json.Json
