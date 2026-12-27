//// A server's progress notification (2026-07-28 basic/patterns/progress):
//// what one `notifications/progress` reports about a request that sent a
//// `progressToken`. Its params are untrusted, so `notification` keeps only an
//// integer token, numbers a float holds exactly, and a short message on one
//// line.

import albedo_bytes/scalars
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Scalars of a message a notification keeps.
pub const message_limit = 256

/// Scalars of a message read for the line it keeps: room for escape
/// sequences around `message_limit` visible ones.
pub const scanned = 4096

/// The largest integer a float holds exactly; a larger one is refused rather
/// than rounded.
const largest_exact = 9_007_199_254_740_992

pub type Progress {
  Progress(progress: Float, total: Option(Float), message: Option(String))
}

/// The token a notification's params name and the progress they report.
/// Error unless the token is an integer and `progress` a number; a `total`
/// that is not a number, or a `message` that is not text, is dropped.
pub fn notification(params: Dynamic) -> Result(#(Int, Progress), Nil) {
  use token <- result.try(field(params, "progressToken", decode.int))
  use progress <- result.map(field(params, "progress", number()))
  let total = field(params, "total", number()) |> option.from_result
  let message =
    field(params, "message", decode.string)
    |> option.from_result
    |> option.map(one_line)
    |> option.then(fn(text) {
      case text {
        "" -> None
        text -> Some(text)
      }
    })
  #(token, Progress(progress, total, message))
}

/// The `mcp_progress` event frame's payload: one update for the call its
/// caller made with `key`.
pub fn to_json(key: String, update: Progress) -> Json {
  json.object([
    #("key", json.string(key)),
    #("progress", json.float(update.progress)),
    #("total", json.nullable(update.total, json.float)),
    #("message", json.nullable(update.message, json.string)),
  ])
}

/// Whether `next` moves past `last`, the progress accepted before it (None
/// before any): the revision has progress increase with every notification.
pub fn advances(last: Option(Float), next: Progress) -> Bool {
  case last {
    None -> True
    Some(last) -> next.progress >. last
  }
}

fn field(
  params: Dynamic,
  name: String,
  decoder: decode.Decoder(a),
) -> Result(a, Nil) {
  decode.run(params, decode.at([name], decoder)) |> result.replace_error(Nil)
}

fn number() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [
    decode.int
    |> decode.then(fn(whole) {
      case int.absolute_value(whole) <= largest_exact {
        True -> decode.success(int.to_float(whole))
        False -> decode.failure(0.0, "a number a float holds exactly")
      }
    }),
  ])
}

/// `line` of at most `message_limit` scalars.
pub fn one_line(text: String) -> String {
  line(text, message_limit)
}

/// The first `limit` scalars of `text` once its terminal escape sequences
/// are gone, with every control, line-separating, or direction-changing
/// character a space, trimmed. Only the first `scanned` scalars are read.
pub fn line(text: String, limit: Int) -> String {
  scalars.take(text, scanned)
  |> string.to_utf_codepoints
  |> list.map(string.utf_codepoint_to_int)
  |> inert([])
  |> list.take(limit)
  |> list.map(fn(code) {
    case shown(code) {
      True -> code
      False -> 0x20
    }
  })
  |> list.filter_map(string.utf_codepoint)
  |> string.from_utf_codepoints
  |> string.trim
}

/// The bytes after ESC that open a control string: OSC, DCS, SOS, PM, APC.
const string_finals = [0x5D, 0x50, 0x58, 0x5E, 0x5F]

/// The C1 forms of the same control strings.
const string_introducers = [0x9D, 0x90, 0x98, 0x9E, 0x9F]

/// `codes` (reversed onto `kept`) without terminal escape sequences (ECMA-48):
/// a control sequence (ESC [ or CSI) through its final byte, a control string
/// (ESC ], P, X, ^ or _, or their C1 forms) through its terminator, and any
/// other escape through its final byte. One still open at the end runs to it.
fn inert(codes: List(Int), kept: List(Int)) -> List(Int) {
  case codes {
    [] -> list.reverse(kept)
    [code, ..rest] ->
      case escaped(code, rest) {
        Ok(after) -> inert(after, kept)
        Error(Nil) -> inert(rest, [code, ..kept])
      }
  }
}

/// What follows the escape sequence `code` opens, when it opens one.
fn escaped(code: Int, rest: List(Int)) -> Result(List(Int), Nil) {
  case code, rest {
    0x1B, [0x5B, ..rest] | 0x9B, rest -> Ok(after_control(rest))
    0x1B, [next, ..after] ->
      case list.contains(string_finals, next) {
        True -> Ok(after_string(after))
        False -> Ok(after_escape(rest))
      }
    0x1B, [] -> Ok([])
    _, _ ->
      case list.contains(string_introducers, code) {
        True -> Ok(after_string(rest))
        False -> Error(Nil)
      }
  }
}

/// What follows a control sequence's parameter and intermediate bytes and
/// its final byte.
fn after_control(codes: List(Int)) -> List(Int) {
  case codes {
    [code, ..rest] if code >= 0x20 && code <= 0x3F -> after_control(rest)
    [code, ..rest] if code >= 0x40 && code <= 0x7E -> rest
    _ -> codes
  }
}

/// What follows a control string's terminator: BEL, ESC \ or ST.
fn after_string(codes: List(Int)) -> List(Int) {
  case codes {
    [] -> []
    [0x07, ..rest] | [0x1B, 0x5C, ..rest] | [0x9C, ..rest] -> rest
    [_, ..rest] -> after_string(rest)
  }
}

/// What follows an escape's intermediate bytes and its final byte.
fn after_escape(codes: List(Int)) -> List(Int) {
  case codes {
    [code, ..rest] if code >= 0x20 && code <= 0x2F -> after_escape(rest)
    [code, ..rest] if code >= 0x30 && code <= 0x7E -> rest
    _ -> codes
  }
}

/// The scalars a message shows as spaces, as inclusive ranges: control
/// characters (Cc), the line and paragraph separators, and the bidirectional
/// controls (Bidi_Control: the Arabic letter mark, the left-to-right and
/// right-to-left marks, and the embeddings, overrides, and isolates).
const hidden = [
  #(0x00, 0x1F),
  #(0x7F, 0x9F),
  #(0x061C, 0x061C),
  #(0x200E, 0x200F),
  #(0x2028, 0x202E),
  #(0x2066, 0x2069),
]

/// Whether a scalar stays as it is.
fn shown(code: Int) -> Bool {
  !list.any(hidden, fn(range) { code >= range.0 && code <= range.1 })
}
