//// The exact known-secret pass. Credentials this daemon holds are read once
//// per export, from the saved credential and configuration files, without
//// their lock, and stay in the export's own process: they are never sent
//// to the redaction worker, written to a file, or logged. Every place a
//// value, or one of its common encodings, appears in a text becomes a
//// marker before the worker sees the text, and the worker keeps those
//// markers as they are. A text the worker returns, and every row written,
//// is checked again for any of them.

import albedo_bytes/scalars
import albedo_sdk/settings_store
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import gleam/uri

/// The known values and their encodings, longest first, each with the
/// index of the value it encodes.
pub opaque type Known {
  Known(variants: List(#(String, Int)))
}

/// The shortest value or encoding the pass looks for.
const minimum = 8

/// Words in a field name whose string value is a credential.
const secret_words = [
  "key", "token", "secret", "password", "passphrase", "credential", "auth",
  "cookie", "private", "bearer", "refresh", "session",
]

/// Field names whose whole object holds credentials: a server's
/// environment and headers.
const secret_maps = ["env", "headers", "environment"]

/// Every file of the home that holds credentials: provider accounts, MCP
/// servers, webhook keys and bot tokens in `creds.json`, sign-ins under way,
/// and this daemon's own client token.
const credential_files = [
  "creds.json", "config.json", "extensions.json", "oauth-logins.json",
  "daemon.json",
]

/// Reads the known values from `home`'s credential files, each only for the
/// moment of reading. A missing file adds nothing; a file that exists but
/// cannot be read or decoded, or a lock that recovery cannot take, is an
/// error, so a half-written credential file never quietly turns the pass
/// off. Values shorter than eight bytes are not matched exactly.
pub fn load(home: String) -> Result(Known, Nil) {
  use documents <- result.try(
    list.try_map(credential_files, fn(name) {
      // nolint: albedo_extension_raw_store -- The known-secret pass must see every credential the home holds.
      settings_store.load(home, name) |> result.replace_error(Nil)
    }),
  )
  documents
  |> list.flat_map(fn(document) { collect_fields(document, False, 0, []) })
  |> list.filter(fn(value) { string.code_unit_size(value) >= minimum })
  |> list.unique
  |> from_values
  |> Ok
}

/// Known values given directly.
fn from_values(values: List(String)) -> Known {
  let variants =
    list.index_map(values, fn(value, index) {
      variants(value) |> list.map(fn(variant) { #(variant, index) })
    })
    |> list.flatten
    |> list.unique
    |> list.sort(fn(a, b) {
      int.compare(string.code_unit_size(b.0), string.code_unit_size(a.0))
    })
  Known(variants)
}

fn collect(
  value: Dynamic,
  secret: Bool,
  depth: Int,
  acc: List(String),
) -> List(String) {
  use <- bool.guard(depth > 16, acc)
  case decode.run(value, decode.string) {
    Ok(text) if secret -> [text, ..acc]
    Ok(_) -> acc
    Error(_) -> collect_inner(value, secret, depth, acc)
  }
}

/// Collects from a list or an object; any other value holds no text.
fn collect_inner(
  value: Dynamic,
  secret: Bool,
  depth: Int,
  acc: List(String),
) -> List(String) {
  let items = decode.run(value, decode.list(decode.dynamic))
  let fields = decode.run(value, decode.dict(decode.string, decode.dynamic))
  case items, fields {
    Ok(items), _ ->
      list.fold(items, acc, fn(acc, item) {
        collect(item, secret, depth + 1, acc)
      })
    _, Ok(fields) -> collect_fields(fields, secret, depth, acc)
    _, _ -> acc
  }
}

fn collect_fields(
  fields: Dict(String, Dynamic),
  secret: Bool,
  depth: Int,
  acc: List(String),
) -> List(String) {
  dict.fold(fields, acc, fn(acc, name, inner) {
    let lowered = string.lowercase(name)
    let inner_secret =
      secret
      || list.contains(secret_maps, lowered)
      || list.any(secret_words, fn(word) { string.contains(lowered, word) })
    collect(inner, inner_secret, depth + 1, acc)
  })
}

/// A value as it may appear in text: itself, JSON-escaped, base64 and
/// base64url with and without padding, and percent-encoded.
fn variants(value: String) -> List(String) {
  let bytes = <<value:utf8>>
  // The JSON string without its two quotes, one byte each.
  let quoted = <<json.to_string(json.string(value)):utf8>>
  let escaped =
    bit_array.slice(quoted, 1, bit_array.byte_size(quoted) - 2)
    |> result.try(bit_array.to_string)
    |> result.unwrap(value)
  let base64 = bit_array.base64_encode(bytes, True)
  let url = bit_array.base64_url_encode(bytes, True)
  [
    value,
    escaped,
    base64,
    trim_padding(base64),
    url,
    trim_padding(url),
    uri.percent_encode(value),
  ]
  |> list.filter(fn(variant) { string.code_unit_size(variant) >= minimum })
  |> list.unique
}

/// Base64 without its padding, which only ever ends it.
fn trim_padding(text: String) -> String {
  string.replace(text, "=", "")
}

/// A marked text: the text with every known value replaced by a marker,
/// and each marker's span in Unicode scalars.
pub type Marked {
  Marked(text: String, keeps: List(Keep))
}

pub type Keep {
  Keep(start: Int, end: Int, marker: String)
}

/// Numbers markers per value, in the order values first appear.
pub opaque type Numbering {
  Numbering(numbers: Dict(Int, Int), next: Int)
}

pub fn numbering() -> Numbering {
  Numbering(dict.new(), 1)
}

pub const category = "known_secret"

type Piece {
  Plain(String)
  Marker(String)
}

/// `piece` with each `found` in its plain text replaced by `marker`.
fn replace(piece: Piece, found: String, marker: String) -> List(Piece) {
  case piece {
    Marker(_) -> [piece]
    Plain(plain) ->
      string.split(plain, found)
      |> list.map(Plain)
      |> list.intersperse(Marker(marker))
  }
}

/// Replaces every known value in `text`, longest encodings first.
pub fn mark(
  known: Known,
  numbering: Numbering,
  text: String,
) -> #(Marked, Numbering) {
  let #(pieces, numbering) =
    list.fold(known.variants, #([Plain(text)], numbering), fn(state, variant) {
      let #(pieces, numbering) = state
      let #(found, index) = variant
      case list.any(pieces, contains(_, found)) {
        False -> state
        True -> {
          let #(number, numbering) = number_for(numbering, index)
          let marker =
            "[REDACTED:" <> category <> "#" <> int.to_string(number) <> "]"
          let pieces = list.flat_map(pieces, replace(_, found, marker))
          #(pieces, numbering)
        }
      }
    })
  let #(parts, keeps, _) =
    list.fold(pieces, #([], [], 0), fn(state, piece) {
      let #(parts, keeps, at) = state
      case piece {
        Plain(plain) -> #([plain, ..parts], keeps, at + scalar_length(plain))
        Marker(marker) -> {
          let length = scalar_length(marker)
          #(
            [marker, ..parts],
            [Keep(at, at + length, marker), ..keeps],
            at + length,
          )
        }
      }
    })
  #(Marked(string.concat(list.reverse(parts)), list.reverse(keeps)), numbering)
}

fn contains(piece: Piece, found: String) -> Bool {
  case piece {
    Plain(plain) -> string.contains(plain, found)
    Marker(_) -> False
  }
}

fn number_for(numbering: Numbering, index: Int) -> #(Int, Numbering) {
  case dict.get(numbering.numbers, index) {
    Ok(number) -> #(number, numbering)
    Error(Nil) -> #(
      numbering.next,
      Numbering(
        dict.insert(numbering.numbers, index, numbering.next),
        numbering.next + 1,
      ),
    )
  }
}

/// Whether any known value or encoding remains in `text`.
pub fn survives(known: Known, text: String) -> Bool {
  list.any(known.variants, fn(variant) { string.contains(text, variant.0) })
}

fn scalar_length(text: String) -> Int {
  scalars.length(text)
}
