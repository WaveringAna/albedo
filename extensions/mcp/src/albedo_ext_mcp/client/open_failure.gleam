//// Why an MCP server did not open, in the words every caller shows it: the
//// session's warning, a listener's status, and the settings check. A server
//// may repeat in its error what albedo sent it, so a reason leaves out each
//// sent value as albedo sent it, percent-encoded, with its control
//// characters as spaces, or in another ASCII case; a value the server
//// changed any other way stays.

import albedo_bytes/scalars
import albedo_ext_mcp/protocol/progress
import albedo_sdk/mcp_check.{type Failure, type Kind, Failure}
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/string
import gleam/uri

/// Values shorter than this stay in a reason: they would hide ordinary words,
/// such as a status number.
const shortest_secret = 4

/// The failure of `kind` for `reason`, on the `line` it gives, or a short
/// reason for its kind when nothing of the server's is left.
pub fn new(kind: Kind, reason: String, secrets: List(String)) -> Failure {
  case line(reason, secrets) {
    "" -> Failure(kind, fallback(kind))
    reason -> Failure(kind, reason)
  }
}

/// `text` on one line of at most `progress.message_limit` scalars without
/// any of `secrets`. They are found in all `progress.scanned` scalars read,
/// before the cut. When reading stopped inside the text, the longest end of
/// what was read that begins a secret goes too: reading may have cut that
/// secret there.
pub fn line(text: String, secrets: List(String)) -> String {
  let read = progress.line(text, progress.scanned)
  let line =
    redact(read, forms(secrets), longer(text, progress.scanned))
    |> progress.one_line
  // A message of nothing but escape codes leaves its lead-in's colon last.
  case string.ends_with(line, ":") {
    True -> scalars.take(line, scalars.length(line) - 1) |> string.trim_end
    False -> line
  }
}

fn fallback(kind: Kind) -> String {
  case kind {
    mcp_check.Unstartable -> "the MCP server could not start"
    mcp_check.Unreachable -> "the MCP server could not be reached"
    mcp_check.TimedOut -> "the MCP server did not answer in time"
    mcp_check.Refused -> "the MCP server refused the connection"
    mcp_check.Malformed -> "the MCP server did not answer as MCP"
    mcp_check.Incompatible ->
      "the MCP server speaks no protocol version albedo speaks"
  }
}

fn longer(text: String, count: Int) -> Bool {
  scalars.length(scalars.take(text, count + 1)) > count
}

/// Each secret as sent, as a line shows it, and percent-encoded, in lower
/// ASCII case. A secret or form shorter than `shortest_secret` is left out.
fn forms(secrets: List(String)) -> List(String) {
  secrets
  |> list.filter(long_enough)
  |> list.flat_map(fn(secret) {
    [
      secret,
      progress.line(secret, progress.scanned),
      uri.percent_encode(secret),
    ]
  })
  |> list.filter(long_enough)
  |> list.map(fold)
  |> list.unique
}

fn long_enough(value: String) -> Bool {
  string.code_unit_size(value) >= shortest_secret
}

/// `text` with every place one of `forms` matches it, in any ASCII case,
/// replaced in one pass, so overlapping matches go as one; when `cut`, its
/// longest end that begins a form goes in the same pass. Text that is not
/// UTF-8 afterwards, which a match cannot cause, is dropped whole.
fn redact(text: String, forms: List(String), cut: Bool) -> String {
  let bytes = <<text:utf8>>
  let lowered = <<fold(text):utf8>>
  let patterns = list.map(forms, fn(form) { <<form:utf8>> })
  let matches = list.flat_map(patterns, occurrences(lowered, _, 0, []))
  let matches = case cut {
    True -> list.append(cut_start(lowered, patterns), matches)
    False -> matches
  }
  let spans =
    matches
    |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
    |> merged([])
  case bit_array.to_string(spliced(bytes, spans, 0, <<>>)) {
    Ok(text) -> text
    Error(Nil) -> ""
  }
}

/// The longest end of `subject` that begins one of `patterns` without being
/// all of it, as an offset and size, if one does.
fn cut_start(subject: BitArray, patterns: List(BitArray)) -> List(#(Int, Int)) {
  let size = bit_array.byte_size(subject)
  let begun =
    list.fold(patterns, 0, fn(longest, pattern) {
      let from = int.max(0, size - bit_array.byte_size(pattern) + 1)
      int.max(longest, begins(subject, size, pattern, from))
    })
  case begun {
    0 -> []
    _ -> [#(size - begun, begun)]
  }
}

/// The size of the end of `subject`, from byte `at` on, that is the start
/// of `pattern`; the first such end is the longest.
fn begins(subject: BitArray, size: Int, pattern: BitArray, at: Int) -> Int {
  use <- bool.guard(when: at >= size, return: 0)
  case bit_array.starts_with(pattern, slice(subject, at, size - at)) {
    True -> size - at
    False -> begins(subject, size, pattern, at + 1)
  }
}

/// Every place `pattern` occurs in `subject` at or after byte `at`, as
/// offsets and sizes added to `found`, those that overlap included.
fn occurrences(
  subject: BitArray,
  pattern: BitArray,
  at: Int,
  found: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  let size = bit_array.byte_size(pattern)
  case bit_array.byte_size(subject) >= size, subject {
    True, <<_, rest:bytes>> -> {
      let found = case bit_array.starts_with(subject, pattern) {
        True -> [#(at, size), ..found]
        False -> found
      }
      occurrences(rest, pattern, at + 1, found)
    }
    _, _ -> found
  }
}

/// Sorted `#(offset, size)` matches as `#(start, end)` spans, those that
/// overlap or touch joined.
fn merged(
  matches: List(#(Int, Int)),
  spans: List(#(Int, Int)),
) -> List(#(Int, Int)) {
  case matches, spans {
    [], _ -> list.reverse(spans)
    [#(at, size), ..rest], [#(start, end), ..before] if at <= end ->
      merged(rest, [#(start, int.max(end, at + size)), ..before])
    [#(at, size), ..rest], _ -> merged(rest, [#(at, at + size), ..spans])
  }
}

fn spliced(
  bytes: BitArray,
  spans: List(#(Int, Int)),
  from: Int,
  out: BitArray,
) -> BitArray {
  case spans {
    [] -> <<
      out:bits,
      slice(bytes, from, bit_array.byte_size(bytes) - from):bits,
    >>
    [#(start, end), ..rest] ->
      spliced(bytes, rest, end, <<
        out:bits,
        slice(bytes, from, start - from):bits,
        "[redacted]":utf8,
      >>)
  }
}

fn slice(bytes: BitArray, at: Int, size: Int) -> BitArray {
  case bit_array.slice(bytes, at, size) {
    Ok(part) -> part
    Error(Nil) -> <<>>
  }
}

/// `text` with each ASCII capital in lower case. No other byte changes, so
/// every byte offset stays where it was.
fn fold(text: String) -> String {
  case bit_array.to_string(folded(<<text:utf8>>, <<>>)) {
    Ok(text) -> text
    Error(Nil) -> text
  }
}

fn folded(bytes: BitArray, out: BitArray) -> BitArray {
  case bytes {
    <<byte, rest:bytes>> if byte >= 0x41 && byte <= 0x5A ->
      folded(rest, <<out:bits, { byte + 0x20 }>>)
    <<byte, rest:bytes>> -> folded(rest, <<out:bits, byte>>)
    _ -> out
  }
}
