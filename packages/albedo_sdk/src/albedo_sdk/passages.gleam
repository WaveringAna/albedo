//// Cuts texts into passages of whole lines and ranks them by the words of a
//// question, for finding the few lines of a long history that answer it.

import albedo_bytes/scalars
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// Consecutive lines of a text, the first of them its `line`th from 0.
pub type Passage {
  Passage(line: Int, lines: List(String))
}

/// A passage ends with the line that takes it past this many characters.
const passage_chars = 900

/// One more than a line shows (`LINE_CHARS` in albedo_passages.py), which is
/// how its reader sees that it was cut.
const line_chars = 601

/// The passages of `text` in order. Together they hold each of its lines, long
/// ones cut.
pub fn cut(text: String) -> List(Passage) {
  let #(done, open, _) =
    string.split(text, "\n")
    |> list.index_fold(#([], Passage(0, []), 0), fn(state, line, at) {
      let #(done, open, size) = state
      let line = clipped(line)
      let size = size + string.code_unit_size(line) + 1
      let open = Passage(..open, lines: [line, ..open.lines])
      case size > passage_chars {
        True -> #([open, ..done], Passage(at + 1, []), 0)
        False -> #(done, open, size)
      }
    })
  case open.lines {
    [] -> done
    _ -> [open, ..done]
  }
  |> list.reverse
  |> list.map(fn(passage) {
    Passage(..passage, lines: list.reverse(passage.lines))
  })
}

fn clipped(line: String) -> String {
  use <- bool.guard(string.code_unit_size(line) <= line_chars, line)
  scalars.take(line, line_chars)
}

/// The BM25 score of each passage for `words`, which are stems
/// (`albedo_passages.stems`), among these passages.
pub fn relevance(passages: List(Passage), words: List(String)) -> List(Float) {
  let wanted =
    Wanted(
      set.from_list(words),
      list.map(words, fn(word) {
        opening(<<word:utf8>>, 0, string.code_unit_size(word))
      })
        |> set.from_list,
      list.fold(words, 0, fn(longest, word) {
        int.max(longest, string.code_unit_size(word))
      })
        + longest_suffix,
    )
  let counted = list.map(passages, count(_, wanted))
  let filled = list.filter(counted, fn(counted) { counted.total > 0 })
  let size = int.to_float(int.max(list.length(filled), 1))
  let mean =
    int.to_float(list.fold(filled, 0, fn(sum, one) { sum + one.total })) /. size
  let weights =
    list.fold(filled, dict.new(), fn(spread, one) {
      dict.fold(one.held, spread, fn(spread, word, _) {
        dict.upsert(spread, word, fn(seen) { option.unwrap(seen, 0) + 1 })
      })
    })
    |> dict.map_values(fn(_, holding) {
      let holding = int.to_float(holding)
      float.logarithm(1.0 +. { size -. holding +. 0.5 } /. { holding +. 0.5 })
      |> result.unwrap(0.0)
    })
  use one <- list.map(counted)
  use score, word, times <- dict.fold(one.held, 0.0)
  let times = int.to_float(times)
  let weight = dict.get(weights, word) |> result.unwrap(0.0)
  let length = int.to_float(one.total) /. mean
  score +. weight *. times *. 2.2 /. { times +. 0.3 +. 0.9 *. length }
}

type Wanted {
  /// `openings` are the words' first two bytes, `longest` the most bytes a word
  /// can have before its ending is cut and still be one of them.
  Wanted(words: Set(String), openings: Set(BitArray), longest: Int)
}

/// How often a passage holds each wanted word, and all the words it holds.
type Counted {
  Counted(held: Dict(String, Int), total: Int)
}

fn count(passage: Passage, wanted: Wanted) -> Counted {
  use counted, line <- list.fold(passage.lines, Counted(dict.new(), 0))
  let bytes = bit_array.from_string(line)
  scan(bytes, bytes, 0, 0, Between, wanted, counted)
}

/// What the byte before the next one was.
type Class {
  Between
  Lower
  Upper
  Digit
  /// U+00C0 to U+1FFF: accented Latin, Greek, Cyrillic, Arabic and others.
  Letter
  /// U+3040 to U+D7FF: Chinese, Japanese and Korean.
  Wide
}

/// Step through `rest`, the bytes of `line` from `at` on, in an open word that
/// began at `start` unless `last` is Between. Words are runs of letters, of wide
/// characters or of digits, as `WORD` in albedo_passages.py has them, split again
/// at camelCase.
fn scan(
  rest: BitArray,
  line: BitArray,
  at: Int,
  start: Int,
  last: Class,
  wanted: Wanted,
  counted: Counted,
) -> Counted {
  case rest {
    // U+3000 to U+303F, the punctuation of Chinese and Japanese.
    <<0xE3, 0x80, _, rest:bits>> -> {
      let counted = close(line, start, at, last, wanted, counted)
      scan(rest, line, at + 3, at, Between, wanted, counted)
    }
    <<byte, rest:bits>> -> {
      let class = classify(byte, last)
      case continues(last, class) {
        True -> scan(rest, line, at + 1, start, class, wanted, counted)
        False -> {
          let counted = close(line, start, at, last, wanted, counted)
          scan(rest, line, at + 1, at, class, wanted, counted)
        }
      }
    }
    _ -> close(line, start, at, last, wanted, counted)
  }
}

fn classify(byte: Int, last: Class) -> Class {
  case byte {
    _ if byte >= 97 && byte <= 122 -> Lower
    _ if byte >= 65 && byte <= 90 -> Upper
    _ if byte >= 48 && byte <= 57 -> Digit
    _ -> other_class(byte, last)
  }
}

/// A character's later bytes have the class of its first.
fn other_class(byte: Int, last: Class) -> Class {
  case byte {
    0xC2 | 0xE2 -> Between
    _ if byte < 0x80 -> Between
    _ if byte < 0xC0 -> last
    _ if byte < 0xE2 -> Letter
    _ if byte < 0xEE -> Wide
    _ -> Between
  }
}

/// Whether a byte of `class` belongs to the same word as the one before it.
fn continues(last: Class, class: Class) -> Bool {
  case last, class {
    Upper, Lower | Upper, Letter | Lower, Letter -> True
    Letter, Lower | Letter, Upper -> True
    _, _ -> last == class
  }
}

/// `counted` with the word that ended before `at`, if one was open.
fn close(
  line: BitArray,
  start: Int,
  at: Int,
  last: Class,
  wanted: Wanted,
  counted: Counted,
) -> Counted {
  case last {
    Between -> counted
    _ -> keep(line, start, at - start, wanted, counted)
  }
}

/// The first two bytes of the word at `start`, or its only one, letters in
/// lower case. The bit that makes a letter lower case is already set in a digit.
/// Bytes outside ASCII all count as one, since lower case can change them.
fn opening(line: BitArray, start: Int, size: Int) -> BitArray {
  case bit_array.slice(line, start, int.min(size, 2)) {
    Ok(<<first, second>>) -> <<lowered(first), lowered(second)>>
    Ok(<<only>>) -> <<lowered(only)>>
    _ -> <<>>
  }
}

fn lowered(byte: Int) -> Int {
  use <- bool.guard(byte >= 0x80, 0x80)
  int.bitwise_or(byte, 0x20)
}

fn keep(
  line: BitArray,
  start: Int,
  size: Int,
  wanted: Wanted,
  counted: Counted,
) -> Counted {
  let counted = Counted(..counted, total: counted.total + 1)
  // Most words end here, before the costlier work of reading them.
  use <- bool.guard(
    size > wanted.longest
      || !set.contains(wanted.openings, opening(line, start, size)),
    counted,
  )
  let word =
    bit_array.slice(line, start, size)
    |> result.try(bit_array.to_string)
    |> result.map(fn(word) { stem(string.lowercase(word)) })
    |> result.unwrap("")
  case set.contains(wanted.words, word) {
    True ->
      Counted(
        ..counted,
        held: dict.upsert(counted.held, word, fn(seen) {
          option.unwrap(seen, 0) + 1
        }),
      )
    False -> counted
  }
}

const suffixes = ["ing", "ed", "es", "s"]

const longest_suffix = 3

/// `word` without its ending, as `albedo_passages.stems` cuts it.
fn stem(word: String) -> String {
  case
    scalars.length(word) > 4,
    list.find(suffixes, string.ends_with(word, _))
  {
    True, Ok(suffix) -> string.remove_suffix(word, suffix)
    _, _ -> word
  }
}
