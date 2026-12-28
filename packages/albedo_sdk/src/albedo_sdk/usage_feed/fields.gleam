//// Provider JSON is sparse. An absent or malformed optional field should
//// lose that reading alone, without discarding other windows in the report.

import albedo_bytes/term
import albedo_clock
import albedo_json
import albedo_json/fields as json_fields
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Object =
  Dict(String, Dynamic)

pub fn parse(body: String) -> Result(Object, Nil) {
  // A valid non-object response has no fields. Invalid JSON is an error.
  albedo_json.decode_with_float(bit_array.from_string(body), provider_float)
  |> result.map(fn(value) { object(value) |> result.unwrap(dict.new()) })
  |> result.replace_error(Nil)
}

// A number outside the BEAM float range carries no usable reading.
// Keep other windows in the same document and never treat it as text.
fn provider_float(token: String) -> Dynamic {
  case float.parse(token) {
    Ok(value) -> dynamic.float(value)
    Error(_) -> term.json_null()
  }
}

pub fn object(value: Dynamic) -> Result(Object, Nil) {
  json_fields.object_fields(value)
  |> result.replace_error(Nil)
}

pub fn read(
  data: Object,
  key: String,
  decoder: decode.Decoder(a),
) -> Option(a) {
  use value <- option.then(dict.get(data, key) |> option.from_result)
  decode.run(value, decoder) |> option.from_result
}

pub fn child(data: Object, key: String) -> Result(Object, Nil) {
  dict.get(data, key) |> result.try(object)
}

pub fn nested(data: Object, key: String) -> Object {
  child(data, key) |> result.unwrap(dict.new())
}

pub fn items(data: Object, key: String) -> List(Dynamic) {
  read(data, key, decode.list(decode.dynamic)) |> option.unwrap([])
}

pub fn text(data: Object, key: String) -> Option(String) {
  read(data, key, decode.string)
}

pub fn value(data: Object, key: String) -> String {
  text(data, key) |> option.unwrap("")
}

// The feed grammar trims exactly the four JSON whitespace bytes.
pub fn trim(text: String) -> String {
  case text {
    " " <> rest | "\t" <> rest | "\r" <> rest | "\n" <> rest -> trim(rest)
    _ -> trim_end(bit_array.from_string(text), string.code_unit_size(text))
  }
}

fn trim_end(bytes: BitArray, size: Int) -> String {
  let last = size - 1
  case bytes {
    <<_:bytes-size(last), byte, _:bytes>>
      if byte == 32 || byte == 9 || byte == 13 || byte == 10
    -> trim_end(bytes, last)
    _ ->
      bit_array.slice(bytes, 0, size)
      |> result.try(bit_array.to_string)
      |> result.unwrap("")
  }
}

pub fn trimmed(data: Object, key: String) -> Option(String) {
  case trim(value(data, key)) {
    "" -> None
    other -> Some(other)
  }
}

pub fn number(data: Object, key: String) -> Option(Float) {
  use raw <- option.then(dict.get(data, key) |> option.from_result)
  case decode.run(raw, decode.float), decode.run(raw, decode.int) {
    Ok(n), _ -> Some(n)
    _, Ok(n) -> decimal(int.to_string(n))
    _, _ -> text(data, key) |> option.then(decimal)
  }
}

fn decimal(raw: String) -> Option(Float) {
  float.parse(raw)
  |> result.lazy_or(fn() { float.parse(raw <> ".0") })
  |> option.from_result
}

pub fn integer(n: Float) -> Option(Int) {
  case n {
    value
      if value >=. -9_223_372_036_854_775_808.0
      && value <. 9_223_372_036_854_775_808.0
    -> Some(float.truncate(value))
    _ -> None
  }
}

pub fn rounded(n: Float) -> Option(Int) {
  use _ <- option.then(integer(n))
  Some(float.round(n))
}

pub fn epoch(n: Float, threshold: Float) -> Option(Int) {
  case n {
    value if value >. threshold -> integer(value)
    _ -> milliseconds(n)
  }
}

pub fn milliseconds(n: Float) -> Option(Int) {
  case n {
    value
      if value <. -9_223_372_036_854_776.0 || value >. 9_223_372_036_854_776.0
    -> None
    _ -> integer(n *. 1000.0)
  }
}

// Providers send local-looking UTC times, compact offsets and fractional
// seconds. Truncate before OTP can round into the next second.
pub fn timestamp(raw: String) -> Option(Int) {
  case bit_array.from_string(trim(raw)) {
    <<date:bytes-size(10), sep, time:bytes-size(8), rest:bytes>>
      if sep == 84 || sep == 116 || sep == 32
    -> {
      let #(ms, zone) = case rest {
        <<".":utf8, digits:bytes>> -> fraction(digits, 0, 100)
        _ -> #(0, rest)
      }
      use offset <- option.then(offset(zone))
      use iso <- option.then(
        bit_array.to_string(<<date:bits, "T":utf8, time:bits, offset:bits>>)
        |> option.from_result,
      )
      use seconds <- option.then(
        albedo_clock.parse_rfc3339(iso) |> option.from_result,
      )
      Some(seconds + ms)
    }
    _ -> None
  }
}

fn fraction(bytes: BitArray, value: Int, place: Int) -> #(Int, BitArray) {
  case bytes {
    <<digit, rest:bytes>> if digit >= 48 && digit <= 57 ->
      fraction(rest, value + { digit - 48 } * place, place / 10)
    _ -> #(value, bytes)
  }
}

fn offset(zone: BitArray) -> Option(BitArray) {
  case zone {
    <<>> | <<"z":utf8>> | <<"Z":utf8>> -> Some(<<"Z":utf8>>)
    <<sign, hours:bytes-size(2), rest:bytes>> if sign == 43 || sign == 45 -> {
      let minutes = case rest {
        <<>> | <<":":utf8>> -> <<"00":utf8>>
        <<":":utf8, value:bytes>> -> value
        _ -> rest
      }
      Some(<<sign, hours:bits, ":":utf8, minutes:bits>>)
    }
    _ -> None
  }
}

// Provider keys use ASCII case folding. Unicode folding can change
// the persisted limit ID and split its history across two keys.
pub fn lowercase(value: String) -> String {
  let bytes = lower_bytes(bit_array.from_string(value), <<>>)
  bit_array.to_string(bytes) |> result.unwrap(value)
}

fn lower_bytes(bytes: BitArray, acc: BitArray) -> BitArray {
  case bytes {
    <<byte, rest:bytes>> if byte >= 65 && byte <= 90 ->
      lower_bytes(rest, <<acc:bits, { byte + 32 }>>)
    <<byte, rest:bytes>> -> lower_bytes(rest, <<acc:bits, byte>>)
    _ -> acc
  }
}

pub fn title(name: String) -> String {
  string.replace(name, "-", "_")
  |> string.split("_")
  |> list.filter_map(fn(part) {
    use #(first, rest) <- result.try(string.pop_grapheme(part))
    case bit_array.from_string(first) {
      <<byte>> if byte >= 97 && byte <= 122 ->
        Ok(string.uppercase(first) <> rest)
      _ -> Ok(part)
    }
  })
  |> string.join(" ")
}
