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
  #(Tail(last, 0), repeats(last, limit, 1))
}

/// Whether `bytes` equal themselves shifted by some unit's length.
fn repeats(bytes: BitArray, size: Int, unit: Int) -> Bool {
  use <- bool.guard(when: unit > int.min(longest_unit, size / 2), return: False)
  bit_array.slice(bytes, 0, size - unit)
  == bit_array.slice(bytes, unit, size - unit)
  || repeats(bytes, size, unit + 1)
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
