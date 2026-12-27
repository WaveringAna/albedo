//// Pages of a released kernel's saved job output, for the run routes while no
//// kernel is attached. Mirrors `albedo_output.read_window` for a finished job.
//// test/harness/jobs/saved_job_window_test.py pages one file through both.

import albedo_file
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The bytes the kernel keeps as a job's tail when no stored tail survives.
const preview = 65_536

/// The sidecar a released kernel wrote beside its state, or an empty listing.
pub fn listing(state_path: String) -> String {
  albedo_file.read(state_path <> ".jobs.json")
  |> result.try(bit_array.to_string)
  |> result.unwrap("{\"jobs\": []}")
}

/// `spill` holds bytes [0, `spilled`). `tail` is the stored end the file
/// lacks. `offset` is `None` for the page that ends the output. Returns the
/// page's start, end, and text, or an error when the bytes were not retained.
pub fn read(
  spill: Option(String),
  spilled: Int,
  seen: Int,
  tail: Option(BitArray),
  offset: Option(Int),
  limit: Int,
) -> Result(#(Int, Int, String), Nil) {
  let source = Source(spill, spilled, seen)
  use tail_bytes <- result.try(case tail {
    Some(bytes) -> Ok(bytes)
    None if seen == 0 -> Ok(<<>>)
    None -> {
      let start = int.max(0, seen - preview)
      range(source, start, seen - start)
    }
  })
  let kept = seen - bit_array.byte_size(tail_bytes)
  let first = case offset {
    None -> int.max(0, seen - limit)
    Some(offset) -> int.min(offset, seen)
  }
  let end = int.min(first + limit, seen)
  use data <- result.try(case first >= kept {
    True -> slice(tail_bytes, first - kept, end - first)
    False -> range(source, first, end - first)
  })
  let #(start, data) = case offset {
    None -> {
      let skip = continuations(data, 0)
      #(first + skip, drop(data, skip))
    }
    Some(_) -> #(first, data)
  }
  let data = case start + bit_array.byte_size(data) == seen {
    True -> data
    False -> take(data, whole_characters(data, 1))
  }
  Ok(#(start, start + bit_array.byte_size(data), decode(data, [])))
}

type Source {
  Source(spill: Option(String), spilled: Int, seen: Int)
}

fn range(source: Source, offset: Int, size: Int) -> Result(BitArray, Nil) {
  let end = int.min(offset + size, source.seen)
  case source.spill {
    _ if size <= 0 -> Ok(<<>>)
    _ if offset >= source.seen -> Ok(<<>>)
    Some(spill) if end <= source.spilled ->
      case albedo_file.read_range(spill, offset, end - offset) {
        Ok(data) ->
          case bit_array.byte_size(data) == end - offset {
            True -> Ok(data)
            False -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn slice(data: BitArray, at: Int, size: Int) -> Result(BitArray, Nil) {
  bit_array.slice(data, at, size)
}

fn drop(data: BitArray, count: Int) -> BitArray {
  bit_array.slice(data, count, bit_array.byte_size(data) - count)
  |> result.unwrap(<<>>)
}

fn take(data: BitArray, count: Int) -> BitArray {
  bit_array.slice(data, 0, count)
  |> result.unwrap(data)
}

fn byte_at(data: BitArray, at: Int) -> Int {
  case bit_array.slice(data, at, 1) {
    Ok(<<byte>>) -> byte
    _ -> 0
  }
}

fn is_continuation(byte: Int) -> Bool {
  int.bitwise_and(byte, 0xC0) == 0x80
}

/// Leading continuation bytes, at most three, that a page starting mid
/// character skips.
fn continuations(data: BitArray, skip: Int) -> Int {
  use <- bool.guard(
    when: skip >= 3 || skip >= bit_array.byte_size(data),
    return: skip,
  )
  case is_continuation(byte_at(data, skip)) {
    True -> continuations(data, skip + 1)
    False -> skip
  }
}

/// How many leading bytes end on a character
/// (`albedo_output.whole_characters`).
fn whole_characters(data: BitArray, back: Int) -> Int {
  let size = bit_array.byte_size(data)
  use <- bool.guard(when: back > 4 || back > size, return: size)
  let byte = byte_at(data, size - back)
  use <- bool.lazy_guard(when: is_continuation(byte), return: fn() {
    whole_characters(data, back + 1)
  })
  let width = case byte {
    _ if byte >= 0xF0 -> 4
    _ if byte >= 0xE0 -> 3
    _ if byte >= 0xC0 -> 2
    _ -> 1
  }
  use <- bool.guard(when: back >= width, return: size)
  size - back
}

/// UTF-8 with each maximal invalid subpart replaced by U+FFFD, as Python's
/// `bytes.decode("utf-8", errors="replace")` does.
fn decode(data: BitArray, done: List(BitArray)) -> String {
  case data {
    <<>> ->
      list.reverse(done)
      |> bit_array.concat
      |> bit_array.to_string
      |> result.unwrap("")
    <<character:utf8_codepoint, rest:bytes>> ->
      decode(rest, [<<character:utf8_codepoint>>, ..done])
    <<lead, rest:bytes>> ->
      decode(skip(lead, rest), [<<0xEF, 0xBF, 0xBD>>, ..done])
    _ -> decode(<<>>, done)
  }
}

/// Drop the continuation bytes that still fit `lead`'s sequence.
fn skip(lead: Int, rest: BitArray) -> BitArray {
  case lead {
    _ if lead >= 0xC2 && lead <= 0xDF -> rest
    _ if lead >= 0xE0 && lead <= 0xEF -> skip_three_byte(lead, rest)
    _ if lead >= 0xF0 && lead <= 0xF4 -> skip_four_byte(lead, rest)
    _ -> rest
  }
}

fn skip_three_byte(lead: Int, rest: BitArray) -> BitArray {
  let #(low, high) = case lead {
    0xE0 -> #(0xA0, 0xBF)
    0xED -> #(0x80, 0x9F)
    _ -> #(0x80, 0xBF)
  }
  case rest {
    <<b, more:bytes>> if b >= low && b <= high -> more
    _ -> rest
  }
}

fn skip_four_byte(lead: Int, rest: BitArray) -> BitArray {
  let #(low, high) = case lead {
    0xF0 -> #(0x90, 0xBF)
    0xF4 -> #(0x80, 0x8F)
    _ -> #(0x80, 0xBF)
  }
  case rest {
    <<b, c, more:bytes>> if b >= low && b <= high && c >= 0x80 && c <= 0xBF ->
      more
    <<b, more:bytes>> if b >= low && b <= high -> more
    _ -> rest
  }
}
