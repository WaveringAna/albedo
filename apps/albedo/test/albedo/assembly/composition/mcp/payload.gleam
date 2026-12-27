//// JSON the MCP suites send and read.

import albedo_bytes/term
import albedo_model
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json

/// The value `key` holds in a decoded JSON object.
pub fn field(value: Dynamic, key: String, decoder: decode.Decoder(a)) -> a {
  let assert Ok(found) = decode.run(value, decode.at([key], decoder))
  found
}

/// JSON text as a decoded value.
pub fn parsed(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// Parsed JSON text as the JSON value it is, for a command that carries it.
pub fn encoded(text: String) -> json.Json {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  albedo_model.encode_value(value)
}

/// Whether a decoded JSON value is `null`.
pub fn is_null(value: Dynamic) -> Bool {
  value == term.json_null()
}
