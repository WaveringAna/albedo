//// Embeddings as they are kept: the first `numbers` of each, rounded to a byte.

import gleam/bit_array
import gleam/float
import gleam/int
import gleam/list
import gleam/result

/// How many numbers a vector keeps. On 114 questions over real sessions, this
/// many rounded ones found as much as the model's full vectors.
pub const numbers = 256

/// The length as a 32-bit float, then a signed byte for each number, scaled so
/// the largest is 127. Keeping the length saves working it out at each
/// comparison.
pub fn pack(vector: List(Float)) -> BitArray {
  let #(rounded, length) = round(vector)
  let bytes = list.map(rounded, fn(number) { <<number>> })
  bit_array.concat([<<length:float-32>>, ..bytes])
}

/// What packed vectors are compared with.
pub opaque type Target {
  Target(numbers: List(Int), length: Float)
}

pub fn target(vector: List(Float)) -> Target {
  let #(rounded, length) = round(vector)
  Target(rounded, length)
}

fn round(vector: List(Float)) -> #(List(Int), Float) {
  let vector = list.take(vector, numbers)
  let largest =
    list.fold(vector, 0.0, fn(largest, number) {
      float.max(largest, float.absolute_value(number))
    })
  let rounded =
    list.map(vector, fn(number) { float.round(number /. largest *. 127.0) })
  let length =
    list.fold(rounded, 0, fn(sum, number) { sum + number * number })
    |> int.square_root
    |> result.unwrap(0.0)
  #(rounded, length)
}

/// The cosine of the angle between a packed vector and `target`, 0 when either
/// has no direction.
pub fn similarity(packed: BitArray, target: Target) -> Float {
  case packed {
    <<length:float-32, bytes:bits>> ->
      int.to_float(dot(bytes, target.numbers, 0)) /. { length *. target.length }
    _ -> 0.0
  }
}

/// Eight numbers at a time, which halves the time of one.
fn dot(bytes: BitArray, numbers: List(Int), sum: Int) -> Int {
  case bytes, numbers {
    <<
      a:signed,
      b:signed,
      c:signed,
      d:signed,
      e:signed,
      f:signed,
      g:signed,
      h:signed,
      bytes:bits,
    >>,
      [i, j, k, l, m, n, o, p, ..numbers]
    ->
      dot(
        bytes,
        numbers,
        sum + a * i + b * j + c * k + d * l + e * m + f * n + g * o + h * p,
      )
    <<a:signed, bytes:bits>>, [i, ..numbers] -> dot(bytes, numbers, sum + a * i)
    _, _ -> sum
  }
}
