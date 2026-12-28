//// zlib streams for small payloads a caller carries through an untrusted
//// round trip. Inflation is bounded, so a hostile stream cannot make the
//// VM allocate more than the caller allows.

import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/list
import gleam/result

/// `bytes` as one zlib stream with its Adler-32 checksum.
@external(erlang, "zlib", "compress")
pub fn compress(bytes: BitArray) -> BitArray

/// The bytes a complete zlib stream holds. A malformed or truncated stream,
/// a checksum mismatch, or output past `max_bytes` is an error. Inflation
/// stops at the bound instead of allocating past it.
pub fn inflate(bytes: BitArray, max_bytes: Int) -> Result(BitArray, Nil) {
  // `zlib` reports a damaged stream by raising.
  albedo_protect.attempt(fn() {
    let stream = open()
    albedo_protect.finally(
      fn() {
        let _initialized = inflate_init(stream)
        let inflated =
          collect(stream, safe_inflate(stream, bytes), [], 0, max_bytes)
        // Raises unless the stream ended with a matching checksum, so a
        // truncated or rewritten stream is refused.
        let _ended = inflate_end(stream)
        inflated
      },
      fn() { close(stream) },
    )
  })
  |> result.flatten
  |> result.replace_error(Nil)
}

fn collect(
  stream: Stream,
  step: Dynamic,
  chunks: List(BitArray),
  size: Int,
  max_bytes: Int,
) -> Result(BitArray, String) {
  let decoded =
    decode.run(step, {
      use tag <- decode.field(0, atom.decoder())
      use chunk <- decode.field(1, decode.dynamic)
      decode.success(#(tag, iolist_to_binary(chunk)))
    })
  case decoded {
    Error(_) -> Error("unexpected inflate step")
    Ok(#(tag, chunk)) -> {
      let size = size + bit_array.byte_size(chunk)
      let chunks = [chunk, ..chunks]
      case size > max_bytes, atom.to_string(tag) {
        True, _ -> Error("inflated past the bound")
        False, "continue" ->
          collect(stream, safe_inflate(stream, <<>>), chunks, size, max_bytes)
        False, "finished" -> Ok(bit_array.concat(list.reverse(chunks)))
        False, _ -> Error("unexpected inflate step")
      }
    }
  }
}

type Stream

@external(erlang, "zlib", "open")
fn open() -> Stream

@external(erlang, "zlib", "close")
fn close(stream: Stream) -> Atom

@external(erlang, "zlib", "inflateInit")
fn inflate_init(stream: Stream) -> Atom

@external(erlang, "zlib", "safeInflate")
fn safe_inflate(stream: Stream, bytes: BitArray) -> Dynamic

@external(erlang, "zlib", "inflateEnd")
fn inflate_end(stream: Stream) -> Atom

@external(erlang, "erlang", "iolist_to_binary")
fn iolist_to_binary(data: Dynamic) -> BitArray
