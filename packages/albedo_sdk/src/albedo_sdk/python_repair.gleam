//// The python tool's replay repair. A model whose token stream corrupts can
//// write cell source full of null bytes, collapsed repeated lines, or
//// newline-escape prefixes; sent back in later requests, that source keeps
//// the corruption going. The host applies `replay_item` to replay items it
//// projects and to the calls a turn sends back, and the kernel's python
//// tool skips the repair note for an unstarted degenerate cell. The repair
//// replaces the cell's `code` with a short note, keeping its first comment
//// line, and leaves every other call and item as it was
//// (`replay.rewrite_tool_input`).
////
//// Lines split and trim by bytes and Unicode characters exactly as OTP's
//// `binary` and `string` modules do, so the verdict matches across releases.

import albedo_bytes/scalars
import albedo_bytes/term
import albedo_json/fields
import albedo_model.{type ReplayItem}
import albedo_model/replay
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/result
import gleam/string

/// The kernel's cell tool, `albedo/kernel/execution/tool.name`, whose calls
/// the repair reads.
const tool = "python"

const elided_note =
  "# [cell source elided: contained degenerate token/newline corruption; rely on the tool result]"

/// `item` with the source of each degenerate python call elided.
pub fn replay_item(item: ReplayItem) -> ReplayItem {
  replay.rewrite_tool_input(item, tool, repair)
}

/// A python call's decoded input with degenerate `code` elided, or
/// `Error(Nil)` when its code is fine or missing.
pub fn repair(input: Dynamic) -> Result(Dynamic, Nil) {
  use code <- result.try(fields.string(input, "code"))
  use <- fields.require(python_source(code))
  put(input, "code", dynamic.string(elided_code(code)))
}

/// Whether a python cell's source shows token-stream corruption: null bytes,
/// repeated-line collapse, or newline-escape prefixes (`\nn`, `u32`, `gpui`).
pub fn python_source(code: String) -> Bool {
  use <- bool.guard(when: has_bytes(code, "\u{0}"), return: True)
  let lines = string.split(code, "\n")
  corrupted_prefixes(lines, 0) >= 2 || has_repeated_lines(lines)
}

fn corrupted_prefixes(lines: List(String), count: Int) -> Int {
  case lines {
    _ if count >= 2 -> count
    [line, ..rest] ->
      case line {
        "n" <> _ | "u" <> _ | "g" <> _ ->
          case has_corrupted_prefix(trim(line, Trailing, "\r")) {
            True -> corrupted_prefixes(rest, count + 1)
            False -> corrupted_prefixes(rest, count)
          }
        _ -> corrupted_prefixes(rest, count)
      }
    [] -> count
  }
}

fn has_corrupted_prefix(line: String) -> Bool {
  case strip_corrupted_prefix(line) {
    Ok("  " <> rest) -> trim(rest, Leading, " ") != ""
    Ok(rest) -> trim(rest, Trailing, " \t") == "}"
    Error(Nil) -> False
  }
}

fn strip_corrupted_prefix(line: String) -> Result(String, Nil) {
  case line {
    "n" <> rest -> Ok(trim(rest, Leading, "n"))
    "u00004e" <> rest | "u32" <> rest | "u33" <> rest | "u4e" <> rest ->
      Ok(rest)
    "gpui" <> rest -> Ok(strip_gpui(rest))
    _ -> Error(Nil)
  }
}

fn strip_gpui(rest: String) -> String {
  case rest {
    "gpui" <> rest -> strip_gpui(rest)
    "gpu" <> rest -> rest
    _ -> rest
  }
}

fn has_repeated_lines(lines: List(String)) -> Bool {
  let kept =
    list.filter_map(lines, fn(line) {
      let trimmed = trim_line(line)
      case
        string.code_unit_size(trimmed) > 20 && !string.starts_with(trimmed, "#")
      {
        True -> Ok(trimmed)
        False -> Error(Nil)
      }
    })
  has_repeated_run(kept) || has_repeated_pairs(kept)
}

fn has_repeated_run(lines: List(String)) -> Bool {
  case lines {
    [a, ..rest] ->
      case rest {
        [b, c, d, ..] -> same(a, b) && same(b, c) && same(c, d)
        _ -> False
      }
      || has_repeated_run(rest)
    [] -> False
  }
}

fn has_repeated_pairs(lines: List(String)) -> Bool {
  case lines {
    [a, ..rest] ->
      case rest {
        [b, c, d, e, f, ..] ->
          same(a, c) && same(c, e) && same(b, d) && same(d, f)
        _ -> False
      }
      || has_repeated_pairs(rest)
    [] -> False
  }
}

// Whether two lines are the same once their counters are dropped. Dropping
// them removes only digits and A-F, so lines that differ in anything else
// differ without paying for the regex: projecting a long history checks
// every cell it ever ran.
fn same(a: String, b: String) -> Bool {
  a == b
  || same_skeleton(bit_array.from_string(a), bit_array.from_string(b))
  && normalize_counters(a) == normalize_counters(b)
}

fn same_skeleton(a: BitArray, b: BitArray) -> Bool {
  case skip_counter_bytes(a), skip_counter_bytes(b) {
    <<x, a_rest:bytes>>, <<y, b_rest:bytes>> ->
      x == y && same_skeleton(a_rest, b_rest)
    a_rest, b_rest -> a_rest == b_rest
  }
}

fn skip_counter_bytes(bytes: BitArray) -> BitArray {
  case bytes {
    <<x, rest:bytes>> if x >= 0x30 && x <= 0x39 || x >= 0x41 && x <= 0x46 ->
      skip_counter_bytes(rest)
    _ -> bytes
  }
}

// Drops a one-digit counter suffix from each word, so `cell1` and `cell2`
// count as the same line.
fn normalize_counters(line: String) -> String {
  re_replace(line, "\\b([A-Za-z_]+)[0-9A-F]\\b", "\\1", [Global])
  |> iolist_to_string
}

// `trim(line, Both, " \t\r")`. A line split on "\n" holds no CR LF, so in
// ASCII every byte is its own grapheme cluster and the bytes say where the
// trim stops without OTP walking every cluster; other lines take OTP's trim.
fn trim_line(line: String) -> String {
  case ascii_kept(bit_array.from_string(line), 0, -1, 0) {
    Ok(#(-1, _)) -> ""
    Ok(#(start, end)) -> binary_part(line, start, end - start)
    Error(Nil) -> trim(line, Both, " \t\r")
  }
}

// The span from the first byte the trim keeps to the end of the last, or an
// error at the first byte outside ASCII.
fn ascii_kept(
  bytes: BitArray,
  at: Int,
  start: Int,
  end: Int,
) -> Result(#(Int, Int), Nil) {
  case bytes {
    <<>> -> Ok(#(start, end))
    <<byte, rest:bytes>> if byte == 0x20 || byte == 0x09 || byte == 0x0D ->
      ascii_kept(rest, at + 1, start, end)
    <<byte, rest:bytes>> if byte < 0x80 ->
      ascii_kept(rest, at + 1, first(start, at), at + 1)
    _ -> Error(Nil)
  }
}

fn first(start: Int, at: Int) -> Int {
  case start {
    -1 -> at
    _ -> start
  }
}

fn elided_code(code: String) -> String {
  case first_comment_line(string.split(code, "\n")) {
    "" -> elided_note
    comment -> comment <> "\n" <> elided_note
  }
}

// The first non-blank line when it is a comment, cut to at most 200 bytes on
// a scalar boundary.
fn first_comment_line(lines: List(String)) -> String {
  case lines {
    [line, ..rest] -> {
      let comment = trim(line, Both, " \t\r")
      case comment {
        "" -> first_comment_line(rest)
        "#" <> _ ->
          case has_bytes(comment, "\u{0}") {
            True -> ""
            False -> scalars.take_bytes(comment, 200)
          }
        _ -> ""
      }
    }
    [] -> ""
  }
}

// Whether `text` holds the bytes of `part`. `string.contains` matches whole
// grapheme clusters, and a NUL byte must count wherever it is.
fn has_bytes(text: String, part: String) -> Bool {
  binary_match(text, part) != atom.to_dynamic(atom.create("nomatch"))
}

@external(erlang, "binary", "part")
fn binary_part(text: String, start: Int, length: Int) -> String

@external(erlang, "binary", "match")
fn binary_match(subject: String, pattern: String) -> Dynamic

fn put(object: Dynamic, key: String, value: Dynamic) -> Result(Dynamic, Nil) {
  use map <- result.map(
    fields.object_fields(object) |> result.replace_error(Nil),
  )
  term.to_dynamic(dict.insert(map, key, value))
}

fn trim(text: String, direction: Direction, characters: String) -> String {
  string_trim(text, direction, string.to_utf_codepoints(characters))
}

type Direction {
  Leading
  Trailing
  Both
}

type Option {
  Global
}

// OTP's `string:trim/3`, which removes whole grapheme clusters from the
// listed characters.
@external(erlang, "string", "trim")
fn string_trim(
  text: String,
  direction: Direction,
  characters: List(UtfCodepoint),
) -> String

@external(erlang, "re", "replace")
fn re_replace(
  text: String,
  pattern: String,
  replacement: String,
  options: List(Option),
) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_string(data: Dynamic) -> String
