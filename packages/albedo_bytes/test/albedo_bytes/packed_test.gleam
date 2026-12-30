//// A damaged compressed column must read as an error, never as different
//// content or as the empty placeholder beside it. OTP's zstd decodes a second
//// or truncated frame without complaint, so only these byte-level cases show
//// that one whole, bounded, checksummed frame is required.

import albedo_bytes/digest
import albedo_bytes/packed
import albedo_bytes/packed/transcript_dictionary
import albedo_bytes/term_codec
import albedo_property
import gleam/bit_array
import gleam/bytes_tree.{type BytesTree}
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

@external(erlang, "zstd", "compress")
fn zstd_compress(data: BytesTree, options: Dict(Atom, Dynamic)) -> BytesTree

@external(erlang, "binary", "copy")
fn repeat_bytes(bytes: BitArray, times: Int) -> BitArray

/// A frame written with settings `packed` does not use.
fn foreign_frame(bytes: BitArray, options: List(#(Atom, Dynamic))) -> BitArray {
  bytes_tree.from_bit_array(bytes)
  |> zstd_compress(dict.from_list(options))
  |> bytes_tree.to_bit_array
}

fn checksummed() -> #(Atom, Dynamic) {
  #(atom.create("checksumFlag"), dynamic.bool(True))
}

fn sample() -> BitArray {
  int.range(from: 1, to: 120, with: "", run: fn(text, line) {
    text <> "line " <> int.to_string(line * line) <> " ✓\n"
  })
  |> bit_array.from_string
}

fn pack(bytes: BitArray) -> BitArray {
  let assert Some(frame) = packed.compress(bytes)
  frame
}

/// A transcript row as `transcript_codec.pack` writes one.
fn cell_row(output: String) -> BitArray {
  let id = "toolu_01Qw7ZrT3nVbKx9LmYcPdEfGh"
  let text =
    "{\"cell_id\":\"5f0c1d9ab7e24c638a1be07d4f92c6b3/"
    <> id
    <> "\",\"status\":\"ok\",\"duration\":0.021,\"output\":\""
    <> output
    <> "\",\"value\":\"\",\"truncated\":false}"
  let none: List(Nil) = []
  term_codec.encode(#(1, #(atom.create("tool_output"), id, text, none)))
}

fn pack_row(row: BitArray) -> BitArray {
  let assert Some(frame) = packed.compress_transcript(packed.dictionary(), row)
  frame
}

pub fn compressible_values_round_trip_at_every_size_class_test() -> Nil {
  // The sizes cross each width of the declared size, the window bound, and
  // the 128 KiB steps the decoder yields.
  [512, 65_791, 65_792, 131_072, 131_073, 524_288, 524_289, 5_000_000]
  |> list.each(fn(size) {
    let assert Ok(bytes) =
      sample()
      |> repeat_bytes(size / 1000 + 1)
      |> bit_array.slice(0, size)
    let frame = pack(bytes)
    assert bit_array.byte_size(frame) < size
    assert packed.decompress(frame) == Ok(bytes)
  })
}

pub fn incompressible_blocks_round_trip_between_compressible_ones_test() -> Nil {
  let bytes =
    bit_array.concat([
      repeat_bytes(<<"a">>, 300_000),
      crypto.strong_random_bytes(300_000),
      repeat_bytes(sample(), 200),
    ])
  assert packed.decompress(pack(bytes)) == Ok(bytes)
}

pub fn values_that_would_not_shrink_stay_as_they_are_test() -> Nil {
  assert packed.compress(<<>>) == None
  assert packed.compress(repeat_bytes(<<"a">>, 511)) == None
  assert packed.compress(crypto.strong_random_bytes(4096)) == None
  assert packed.compress(<<sample():bits, 1:1>>) == None
  assert packed.compress(repeat_bytes(<<0>>, 67_108_865)) == None
}

pub fn a_changed_byte_never_reads_as_other_content_test() -> Nil {
  let row = cell_row("a short result")
  changed_bytes_are_errors(sample(), pack(sample()))
  changed_bytes_are_errors(row, pack_row(row))
}

fn changed_bytes_are_errors(bytes: BitArray, frame: BitArray) -> Nil {
  int.range(from: 0, to: bit_array.byte_size(frame), with: Nil, run: fn(_, at) {
    let assert <<before:bytes-size(at), byte, after:bytes>> = frame
    list.each([0x01, 0x10, 0x80, 0xFF], fn(mask) {
      let changed = int.bitwise_exclusive_or(byte, mask)
      case
        packed.decompress_transcript(packed.dictionary(), <<
          before:bits,
          changed,
          after:bits,
        >>)
      {
        Error(Nil) -> Nil
        Ok(read) -> {
          assert read == bytes
          Nil
        }
      }
    })
  })
}

pub fn a_cut_or_extended_frame_is_an_error_test() -> Nil {
  cut_or_extended_is_an_error(pack(sample()))
  cut_or_extended_is_an_error(pack_row(cell_row("a short result")))
}

fn cut_or_extended_is_an_error(frame: BitArray) -> Nil {
  int.range(
    from: 0,
    to: bit_array.byte_size(frame),
    with: Nil,
    run: fn(_, size) {
      let assert Ok(cut) = bit_array.slice(frame, 0, size)
      assert packed.decompress_transcript(packed.dictionary(), cut)
        == Error(Nil)
    },
  )
  let empty_frame = foreign_frame(<<>>, [checksummed()])
  let skippable_frame = <<0x184D2A50:32-little, 3:32-little, "abc">>
  list.each([<<0>>, frame, empty_frame, skippable_frame, <<1:1>>], fn(extra) {
    assert packed.decompress_transcript(packed.dictionary(), <<
        frame:bits,
        extra:bits,
      >>)
      == Error(Nil)
  })
  assert packed.decompress_transcript(packed.dictionary(), <<
      skippable_frame:bits,
      frame:bits,
    >>)
    == Error(Nil)
}

pub fn frames_outside_the_format_are_errors_test() -> Nil {
  let bytes = repeat_bytes(sample(), 1000)
  // The same content is accepted within the window and refused past it.
  let window = fn(log) {
    foreign_frame(bytes, [
      checksummed(),
      #(atom.create("windowLog"), dynamic.int(log)),
    ])
  }
  assert packed.decompress(window(19)) == Ok(bytes)
  assert packed.decompress(window(20)) == Error(Nil)
  assert packed.decompress(foreign_frame(sample(), [])) == Error(Nil)
  let unsized =
    foreign_frame(sample(), [
      checksummed(),
      #(atom.create("contentSizeFlag"), dynamic.bool(False)),
    ])
  assert packed.decompress(unsized) == Error(Nil)
  let too_large =
    foreign_frame(repeat_bytes(<<0>>, 67_108_865), [checksummed()])
  assert packed.decompress(too_large) == Error(Nil)
}

pub fn a_frame_holding_more_or_less_than_it_declares_is_an_error_test() -> Nil {
  let frame = pack(sample())
  let assert <<head:bytes-size(5), size:16-little, rest:bytes>> = frame
  list.each([size - 1, size + 1], fn(size) {
    assert packed.decompress(<<head:bits, size:16-little, rest:bits>>)
      == Error(Nil)
  })
  // Each run-length block turns four bytes into 128 KiB: 2 GiB in total.
  let block = <<{ 131_072 * 8 + 2 }:24-little, 0>>
  let bomb = <<
    0xFD2FB528:32-little,
    0x84,
    0x48,
    1_000_000:32-little,
    repeat_bytes(block, 16_384):bits,
    1:24-little,
    0:32,
  >>
  assert packed.decompress(bomb) == Error(Nil)
}

pub fn arbitrary_bytes_never_crash_the_reader_test() -> Nil {
  albedo_property.run(200, qcheck.bit_array(), fn(bytes) {
    assert packed.decompress(bytes) == Error(Nil)
    let framed = <<0xFD2FB528:32-little, 0x64, bytes:bits>>
    assert packed.decompress(framed) == Error(Nil)
    assert packed.decompress_transcript(packed.dictionary(), <<
        0xD1,
        0x24,
        bytes:bits,
      >>)
      == Error(Nil)
  })
}

/// Saved rows read back only while these bytes stay as they are.
pub fn the_transcript_dictionary_never_changes_test() -> Nil {
  assert digest.hex(digest.sha256(transcript_dictionary.bytes()))
    == "1037bd199876900ee66f7fb64693c75e82fe83bfe30799b3c6ff5f86c320f63f"
}

pub fn a_transcript_row_takes_its_smallest_form_test() -> Nil {
  let short = cell_row("a short result")
  assert packed.compress(short) == None
  let assert <<0xD1, _:bytes>> = pack_row(short)

  let lines = string.repeat("a line of output, ", 8000)
  let gen =
    qcheck.tuple2(
      qcheck.from_generators(qcheck.bounded_int(0, 700), [
        qcheck.bounded_int(700, 20_000),
        // Around the largest row that is tried with the dictionary.
        qcheck.bounded_int(130_700, 131_100),
      ]),
      qcheck.string(),
    )
  albedo_property.run(100, gen, fn(item) {
    let #(size, seed) = item
    let row = cell_row(seed <> string.slice(lines, size % 40, size))
    let kept = case packed.compress_transcript(packed.dictionary(), row) {
      None -> row
      Some(frame) -> {
        assert packed.decompress_transcript(packed.dictionary(), frame)
          == Ok(row)
        assert bit_array.byte_size(frame) + 16 <= bit_array.byte_size(row)
        frame
      }
    }
    case packed.compress(row) {
      Some(plain) -> {
        assert bit_array.byte_size(kept) <= bit_array.byte_size(plain)
        assert packed.decompress(plain) == Ok(row)
      }
      None -> Nil
    }
  })
}

pub fn a_transcript_row_that_saves_little_stays_as_it_is_test() -> Nil {
  assert packed.compress_transcript(packed.dictionary(), <<>>) == None
  assert packed.compress_transcript(
      packed.dictionary(),
      term_codec.encode("short"),
    )
    == None
  list.each([64, 511, 512, 4096, 131_072, 131_073], fn(size) {
    let bytes = crypto.strong_random_bytes(size)
    assert packed.compress_transcript(packed.dictionary(), bytes) == None
  })
  assert packed.compress_transcript(packed.dictionary(), <<
      cell_row(""):bits,
      1:1,
    >>)
    == None
}

/// A frame read without the dictionary it needs, or with another version's
/// first byte, is an error.
pub fn a_transcript_frame_needs_its_own_version_test() -> Nil {
  let assert <<version, frame:bytes>> = pack_row(cell_row("a short result"))
  assert packed.decompress(<<0xFD2FB528:32-little, frame:bits>>) == Error(Nil)
  assert packed.decompress_transcript(packed.dictionary(), <<
      version,
      pack(sample()):bits,
    >>)
    == Error(Nil)
  int.range(from: 0, to: 256, with: Nil, run: fn(_, other) {
    assert other == version
      || packed.decompress_transcript(packed.dictionary(), <<other, frame:bits>>)
      == Error(Nil)
  })
}

pub fn text_fills_exactly_one_column_test() -> Nil {
  let long = string.repeat("héllo ✓ 🚀 ", 100)
  let assert #("", Some(frame)) = packed.text(long)
  assert packed.read_text("", Some(frame)) == Ok(long)
  assert packed.text("short") == #("short", None)
  assert packed.read_text("short", None) == Ok("short")
  assert packed.text("") == #("", None)
  assert packed.read_text("", None) == Ok("")
}

pub fn unreadable_text_columns_are_errors_test() -> Nil {
  let assert #("", Some(frame)) = packed.text(string.repeat("text ", 200))
  assert packed.read_text("text", Some(frame)) == Error(Nil)
  assert packed.read_text("", Some(<<>>)) == Error(Nil)
  let not_utf8 = pack(repeat_bytes(<<0xFF, 0xFE>>, 400))
  assert packed.read_text("", Some(not_utf8)) == Error(Nil)
}
