//// Compressed storage for text and bytes kept in a database column.
////
//// A packed value is one zstd frame that declares its decoded size and ends
//// with a checksum. Reading refuses every other frame, so a damaged row is an
//// error instead of different content.

import albedo_bytes
import albedo_bytes/term_codec
import albedo_protect
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Smaller values save too little to repay decoding them.
const minimum_bytes = 512

/// The largest decoded value. A larger one is stored as it is.
const maximum_bytes = 67_108_864

/// Level 1's own largest window. A frame's window is memory its decoder must
/// hold, so a frame that asks for more is refused.
const window_log = 19

const maximum_window = 524_288

/// `bytes` as one frame, or `None` when they should be stored as they are:
/// under 512 bytes, over 64 MiB, or no smaller once compressed.
pub fn compress(bytes: BitArray) -> Option(BitArray) {
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(
    when: size < minimum_bytes
      || size > maximum_bytes
      || bit_array.bit_size(bytes) % 8 != 0,
    return: None,
  )
  let frame =
    bytes
    |> bytes_tree.from_bit_array
    |> zstd_compress(compress_options())
    |> bytes_tree.to_bit_array
  case bit_array.byte_size(frame) < size {
    True -> Some(frame)
    False -> None
  }
}

/// The bytes `compress` packed into `frame`. Truncated or damaged input,
/// trailing bytes, and a frame without a checksum or past the size and window
/// bounds are errors.
pub fn decompress(frame: BitArray) -> Result(BitArray, Nil) {
  use size <- result.try(declared_size(frame))
  // `zstd` reports a damaged frame by raising.
  albedo_protect.attempt(fn() {
    use context <- result.try(zstd_context(Decompress))
    albedo_protect.finally(fn() { collect(context, frame, size, [], 0) }, fn() {
      zstd_close(context)
    })
  })
  |> result.replace_error(Nil)
  |> result.flatten
}

/// The text column and the frame column to store for `value`. The text is
/// empty when the frame holds the value.
pub fn text(value: String) -> #(String, Option(BitArray)) {
  case compress(<<value:utf8>>) {
    Some(frame) -> #("", Some(frame))
    None -> #(value, None)
  }
}

/// The value `text` split into these two columns. A row that fills both is an
/// error, because either could be the stale one.
pub fn read_text(
  plain: String,
  frame: Option(BitArray),
) -> Result(String, Nil) {
  case plain, frame {
    _, None -> Ok(plain)
    "", Some(frame) -> decompress(frame) |> result.try(albedo_bytes.utf8)
    _, Some(_) -> Error(Nil)
  }
}

/// The decoded size a frame declares, once its layout is known to be one
/// whole frame within the bounds. OTP's decoder accepts frames placed one after
/// another and its header reader accepts a cut header, so the layout is read
/// here.
fn declared_size(frame: BitArray) -> Result(Int, Nil) {
  case frame {
    // The descriptor's bits: size width, single segment, unused, reserved,
    // checksum, dictionary width.
    <<0xFD2FB528:32-little, width:2, single:1, 0:2, 1:1, 0:2, rest:bytes>> -> {
      use #(window, rest) <- result.try(declared_window(single, rest))
      use #(size, blocks) <- result.try(case width, rest {
        0, <<size, blocks:bytes>> if single == 1 -> Ok(#(size, blocks))
        1, <<size:16-little, blocks:bytes>> -> Ok(#(size + 256, blocks))
        2, <<size:32-little, blocks:bytes>> -> Ok(#(size, blocks))
        3, <<size:64-little, blocks:bytes>> -> Ok(#(size, blocks))
        // The frame does not say how large its content is.
        _, _ -> Error(Nil)
      })
      let window = option.unwrap(window, size)
      let bounded = size <= maximum_bytes && window <= maximum_window
      case bounded && is_whole(blocks) {
        True -> Ok(size)
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// The window a frame declares and the bytes after it. A single-segment frame
/// declares none, because its window is its content size.
fn declared_window(
  single: Int,
  bytes: BitArray,
) -> Result(#(Option(Int), BitArray), Nil) {
  case single, bytes {
    1, _ -> Ok(#(None, bytes))
    _, <<exponent:5, mantissa:3, rest:bytes>> -> {
      let base = int.bitwise_shift_left(1024, exponent)
      Ok(#(Some(base + base / 8 * mantissa), rest))
    }
    _, _ -> Error(Nil)
  }
}

/// Whether `blocks` run to a last block followed by only the checksum.
fn is_whole(blocks: BitArray) -> Bool {
  case blocks {
    <<header:24-little, rest:bytes>> -> {
      let size = case int.bitwise_and(header, 0b110) {
        // A run-length block stores one byte, whatever size it declares.
        0b010 -> 1
        _ -> int.bitwise_shift_right(header, 3)
      }
      case rest, int.bitwise_and(header, 1) {
        <<_:bytes-size(size), _checksum:bytes-size(4)>>, 1 -> True
        <<_:bytes-size(size), rest:bytes>>, 0 -> is_whole(rest)
        _, _ -> False
      }
    }
    _ -> False
  }
}

/// Decodes in the steps `zstd` yields, at most 128 KiB each, and stops at
/// `size`, so a frame that holds more than it declares allocates little more.
fn collect(
  context: Context,
  frame: BitArray,
  size: Int,
  chunks: List(BitArray),
  total: Int,
) -> Result(BitArray, Nil) {
  use #(rest, chunk) <- result.try(
    case term_codec.tuple(zstd_stream(context, frame)) {
      Ok([_, chunk]) -> Ok(#(None, chunk))
      Ok([_, rest, chunk]) ->
        term_codec.binary(rest) |> result.map(fn(rest) { #(Some(rest), chunk) })
      _ -> Error(Nil)
    },
  )
  use chunk <- result.try(term_codec.binary(chunk))
  let total = total + bit_array.byte_size(chunk)
  case rest {
    Some(rest) if total <= size ->
      collect(context, rest, size, [chunk, ..chunks], total)
    // The checksum is the last input read, after all output is written.
    None if total == size ->
      Ok(bit_array.concat(list.reverse([chunk, ..chunks])))
    _ -> Error(Nil)
  }
}

fn compress_options() -> Dict(Atom, Dynamic) {
  dict.from_list([
    #(atom.create("compressionLevel"), dynamic.int(1)),
    #(atom.create("windowLog"), dynamic.int(window_log)),
    #(atom.create("checksumFlag"), dynamic.bool(True)),
  ])
}

type Mode {
  Decompress
}

type Context

@external(erlang, "zstd", "compress")
fn zstd_compress(data: BytesTree, options: Dict(Atom, Dynamic)) -> BytesTree

@external(erlang, "zstd", "context")
fn zstd_context(mode: Mode) -> Result(Context, Nil)

@external(erlang, "zstd", "stream")
fn zstd_stream(context: Context, data: BitArray) -> Dynamic

@external(erlang, "zstd", "close")
fn zstd_close(context: Context) -> Atom
