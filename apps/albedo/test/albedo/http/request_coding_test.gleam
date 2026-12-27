//// `http_coding.decode` refuses truncated, trailing, oversized, and
//// undeclared-size zstd bodies instead of reading them in part.

import albedo/http/transport/http_coding.{Gzip, Malformed, TooLarge, Zstd}
import gleam/bit_array
import gleam/dynamic.{type Dynamic}

const text = <<"{\"model\":\"p/m\",\"input\":\"coded\"}">>

@external(erlang, "zlib", "gzip")
fn gzip(data: BitArray) -> BitArray

@external(erlang, "zstd", "compress")
fn zstd_iodata(data: BitArray) -> Dynamic

@external(erlang, "erlang", "iolist_to_binary")
fn to_binary(data: Dynamic) -> BitArray

fn zstd(data: BitArray) -> BitArray {
  to_binary(zstd_iodata(data))
}

/// A raw zstd frame that declares no content size, as streaming encoders
/// write: magic, a header with a 1 KiB window, and the block.
fn unsized(data: BitArray) -> BitArray {
  let size = bit_array.byte_size(data)
  <<0x28, 0xB5, 0x2F, 0xFD, 0, 0, { 1 + size * 8 }:little-size(24), data:bits>>
}

fn cut(data: BitArray, drop: Int) -> BitArray {
  let assert Ok(head) =
    bit_array.slice(data, 0, bit_array.byte_size(data) - drop)
  head
}

fn zero_byte(data: BitArray, at: Int) -> BitArray {
  let assert Ok(head) = bit_array.slice(data, 0, at)
  let assert Ok(tail) =
    bit_array.slice(data, at + 1, bit_array.byte_size(data) - at - 1)
  <<head:bits, 0:size(8), tail:bits>>
}

pub fn whole_bodies_decode_test() -> Nil {
  assert http_coding.decode(gzip(text), Gzip, 1000) == Ok(text)
  assert http_coding.decode(
      <<gzip(<<"{\"a\"":utf8>>):bits, gzip(<<":1}">>):bits>>,
      Gzip,
      1000,
    )
    == Ok(<<"{\"a\":1}">>)
  assert http_coding.decode(gzip(<<>>), Gzip, 0) == Ok(<<>>)
  assert http_coding.decode(zstd(text), Zstd, 1000) == Ok(text)
  assert http_coding.decode(gzip(text), Gzip, bit_array.byte_size(text))
    == Ok(text)
}

pub fn bodies_over_their_limit_are_too_large_test() -> Nil {
  let limit = bit_array.byte_size(text) - 1
  assert http_coding.decode(gzip(text), Gzip, limit) == Error(TooLarge)
  assert http_coding.decode(zstd(text), Zstd, limit) == Error(TooLarge)
  let zeros = <<0:size(8_000_000)-unit(8)>>
  assert http_coding.decode(gzip(zeros), Gzip, 1_000_000) == Error(TooLarge)
}

pub fn partial_or_foreign_bodies_are_malformed_test() -> Nil {
  assert http_coding.decode(cut(gzip(text), 4), Gzip, 1000) == Error(Malformed)
  assert http_coding.decode(<<gzip(text):bits, "x">>, Gzip, 1000)
    == Error(Malformed)
  assert http_coding.decode(<<>>, Gzip, 1000) == Error(Malformed)
  assert http_coding.decode(text, Gzip, 1000) == Error(Malformed)
  assert http_coding.decode(cut(zstd(text), 3), Zstd, 1000) == Error(Malformed)
  assert http_coding.decode(<<zstd(text):bits, zstd(text):bits>>, Zstd, 1000)
    == Error(Malformed)
  assert http_coding.decode(text, Zstd, 1000) == Error(Malformed)
}

/// The daemon's zstd contract: a frame must declare the size it decodes to.
pub fn zstd_without_a_declared_size_is_malformed_test() -> Nil {
  assert http_coding.decode(unsized(text), Zstd, 1000) == Error(Malformed)
}

/// A valid header with a corrupt compressed block is malformed, not a crash.
pub fn a_corrupt_zstd_payload_is_malformed_test() -> Nil {
  let zeros = <<0:size(80_000)-unit(8)>>
  let frame = zstd(zeros)
  let corrupt = zero_byte(frame, bit_array.byte_size(frame) - 3)
  assert http_coding.decode(corrupt, Zstd, 100_000) == Error(Malformed)
}
