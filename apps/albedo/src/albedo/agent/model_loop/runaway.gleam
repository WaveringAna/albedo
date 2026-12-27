//// Notices a stream that writes the same few bytes over and over, so its call
//// can be stopped. See robot-docs/sessions.md, "Repeating text".

import albedo_model as types
import albedo_process/local
import albedo_sdk/settings
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/option
import gleam/result

/// The end of what a stream wrote, and how many of its bytes are unchecked.
pub opaque type Tail {
  Tail(bytes: BitArray, unchecked: Int)
}

pub const empty = Tail(<<>>, 0)

/// The longest repeated text, in bytes, that is noticed.
const longest_unit = 64

/// How many new bytes make another check worth its cost.
const check_every = 64

/// The tail after `text`, and whether its last `limit` bytes are one short
/// text repeated.
pub fn add(tail: Tail, text: String, limit: Int) -> #(Tail, Bool) {
  let added = bit_array.from_string(text)
  let bytes = bit_array.append(tail.bytes, added)
  let unchecked = tail.unchecked + bit_array.byte_size(added)
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(when: size < limit || unchecked < check_every, return: #(
    Tail(bytes, unchecked),
    False,
  ))
  let last = bit_array.slice(bytes, size - limit, limit) |> result.unwrap(bytes)
  #(Tail(last, 0), result.is_ok(repeated(last, limit, 1)))
}

/// The length of the shortest unit, from `unit` up, that `bytes` repeat: they
/// equal themselves shifted by it.
fn repeated(bytes: BitArray, size: Int, unit: Int) -> Result(Int, Nil) {
  use <- bool.guard(
    when: unit > int.min(longest_unit, size / 2),
    return: Error(Nil),
  )
  case
    bit_array.slice(bytes, 0, size - unit)
    == bit_array.slice(bytes, unit, size - unit)
  {
    True -> Ok(unit)
    False -> repeated(bytes, size, unit + 1)
  }
}

/// `text` up to the first copy of what its end repeats, when that would have
/// stopped a stream under `limit`. A model that reads a page of its own
/// repeats may start on another.
pub fn trim(text: String, limit: settings.Limit) -> String {
  let bytes = bit_array.from_string(text)
  let size = bit_array.byte_size(bytes)
  let kept = case limit {
    settings.Limited(limit) ->
      bit_array.slice(bytes, size - limit, limit)
      |> result.try(repeated(_, limit, 1))
      |> result.map(fn(unit) { first(bytes, size - limit, unit) + unit })
    settings.Unlimited -> Error(Nil)
  }
  case kept {
    Ok(end) -> whole(bytes, end)
    Error(Nil) -> text
  }
}

/// Where the repeats of `unit` bytes that hold at `at` begin.
fn first(bytes: BitArray, at: Int, unit: Int) -> Int {
  let same =
    at > 0
    && bit_array.slice(bytes, at - 1, 1)
    == bit_array.slice(bytes, at - 1 + unit, 1)
  case same {
    True -> first(bytes, at - 1, unit)
    False -> at
  }
}

/// The first `end` bytes, and the rest of a character that `end` splits.
fn whole(bytes: BitArray, end: Int) -> String {
  case bit_array.slice(bytes, 0, end) |> result.try(bit_array.to_string) {
    Ok(text) -> text
    Error(Nil) -> whole(bytes, end + 1)
  }
}

fn key() -> local.Key(String, Tail) {
  local.key("runaway", "tail")
}

/// Forgets what an earlier attempt streamed in this process.
pub fn reset() -> Nil {
  let _previous = local.take(key())
  Nil
}

/// Whether `event` leaves this process's stream repeating itself. Call
/// arguments are not watched: code and data may repeat on purpose.
pub fn looping(limit: settings.Limit, event: types.Event) -> Bool {
  case limit, event {
    settings.Limited(limit), types.TextDelta(_, _, text)
    | settings.Limited(limit), types.ThinkingDelta(text)
    -> {
      let #(tail, looping) =
        local.get(key()) |> option.unwrap(empty) |> add(text, limit)
      local.put(key(), tail)
      looping
    }
    _, _ -> False
  }
}
