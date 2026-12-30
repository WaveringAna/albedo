//// Only the framing is checked. A clip that passes may still fail to play.
//// mp3 and flac are only checked at the start, not to the end.

import albedo_image/clip_mpeg
import gleam/bit_array
import gleam/bool
import gleam/int
import gleam/result

pub fn mime(bytes: BitArray) -> Result(String, Nil) {
  case bytes {
    <<"RIFF":utf8, size:little-size(32), "WAVE":utf8, chunks:bytes>> ->
      case
        size + 8 == bit_array.byte_size(bytes)
        && riff_has(chunks, "fmt ", 16)
        && riff_has(chunks, "data", 1)
      {
        True -> Ok("audio/wav")
        False -> Error(Nil)
      }
    <<"fLaC":utf8, blocks:bytes>> -> flac(blocks)
    <<"OggS":utf8, _:bytes>> -> ogg(bytes)
    <<_:size(32), "ftyp":utf8, _:bytes>> -> mp4(bytes)
    <<0x1A, 0x45, 0xDF, 0xA3, rest:bytes>> -> webm(rest)
    _ -> clip_mpeg.mime(bytes)
  }
}

pub fn kind(prefix: BitArray) -> Result(String, Nil) {
  case prefix {
    <<"RIFF":utf8, _:size(32), "WAVE":utf8, _:bytes>> -> Ok("audio/wav")
    <<"fLaC":utf8, _:bytes>> -> Ok("audio/flac")
    <<"OggS":utf8, _:bytes>> -> Ok("audio/ogg")
    <<_:size(32), "ftyp":utf8, brand:bytes-size(4), _:bytes>> -> mp4_type(brand)
    <<0x1A, 0x45, 0xDF, 0xA3, _:bytes>> -> Ok("video/webm")
    _ -> clip_mpeg.kind(prefix)
  }
}

fn riff_has(chunks: BitArray, kind: String, minimum: Int) -> Bool {
  let wanted = <<kind:utf8>>
  case chunks {
    <<found:bytes-size(4), size:little-size(32), rest:bytes>>
      if found == wanted
    -> size >= minimum && size <= bit_array.byte_size(rest)
    <<_:bytes-size(4), size:little-size(32), rest:bytes>> ->
      case rest {
        <<_:bytes-size(size), _:bytes-size(size % 2), tail:bytes>> ->
          riff_has(tail, kind, minimum)
        _ -> False
      }
    _ -> False
  }
}

fn flac(blocks: BitArray) -> Result(String, Nil) {
  case blocks {
    <<_:size(1), 0:size(7), 34:size(24), _:bytes>> -> flac_blocks(blocks)
    _ -> Error(Nil)
  }
}

fn flac_blocks(blocks: BitArray) -> Result(String, Nil) {
  case blocks {
    <<last:size(1), _:size(7), size:size(24), _:bytes-size(size), rest:bytes>> ->
      case last, rest {
        1, <<0b11111111111110:size(14), _:size(2), _:bytes>> -> Ok("audio/flac")
        1, _ -> Error(Nil)
        _, _ -> flac_blocks(rest)
      }
    _ -> Error(Nil)
  }
}

fn ogg(bytes: BitArray) -> Result(String, Nil) {
  case bytes {
    <<
      "OggS":utf8,
      0,
      _,
      _:bytes-size(20),
      count,
      _:bytes-size(count),
      rest:bytes,
    >> ->
      case rest {
        <<"OpusHead":utf8, _:bytes>>
        | <<1, "vorbis":utf8, _:bytes>>
        | <<0x7F, "FLAC":utf8, _:bytes>>
        | <<"Speex   ":utf8, _:bytes>> ->
          case ogg_pages(bytes) {
            True -> Ok("audio/ogg")
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn ogg_pages(bytes: BitArray) -> Bool {
  case bytes {
    <<>> -> True
    <<
      "OggS":utf8,
      0,
      _,
      _:bytes-size(20),
      count,
      table:bytes-size(count),
      rest:bytes,
    >> -> {
      let size = segments(table)
      case rest {
        <<_:bytes-size(size), tail:bytes>> -> ogg_pages(tail)
        _ -> False
      }
    }
    _ -> False
  }
}

fn segments(table: BitArray) -> Int {
  case table {
    <<size, rest:bytes>> -> size + segments(rest)
    _ -> 0
  }
}

fn mp4(bytes: BitArray) -> Result(String, Nil) {
  use mime <- result.try(case bytes {
    <<_:size(32), "ftyp":utf8, brand:bytes-size(4), _:bytes>> -> mp4_type(brand)
    _ -> Error(Nil)
  })
  case boxes(bytes, False) {
    True -> Ok(mime)
    False -> Error(Nil)
  }
}

fn mp4_type(brand: BitArray) -> Result(String, Nil) {
  case brand {
    <<"M4A ":utf8>> | <<"M4B ":utf8>> -> Ok("audio/mp4")
    // quicktime has mp4 boxes too, but it is not mp4.
    <<"qt  ":utf8>> -> Error(Nil)
    _ -> Ok("video/mp4")
  }
}

fn boxes(bytes: BitArray, movie: Bool) -> Bool {
  case bytes {
    <<>> -> movie
    <<0:size(32), kind:bytes-size(4), _:bytes>> -> movie || kind == <<"moov">>
    <<1:size(32), kind:bytes-size(4), size:size(64), rest:bytes>>
      if size >= 16
    -> box_tail(rest, size - 16, movie || kind == <<"moov">>)
    <<size:size(32), kind:bytes-size(4), rest:bytes>> if size >= 8 ->
      box_tail(rest, size - 8, movie || kind == <<"moov">>)
    _ -> False
  }
}

fn box_tail(rest: BitArray, size: Int, movie: Bool) -> Bool {
  case rest {
    <<_:bytes-size(size), tail:bytes>> -> boxes(tail, movie)
    _ -> False
  }
}

/// a streaming recorder leaves the segment size unknown, and that still passes.
fn webm(rest: BitArray) -> Result(String, Nil) {
  use #(header, rest) <- result.try(known_body(rest))
  use <- bool.guard(when: !webm_doctype(header), return: Error(Nil))
  case rest {
    <<0x18, 0x53, 0x80, 0x67, segment:bytes>> ->
      case vint(segment) {
        Ok(#(Unknown, _)) -> Ok("video/webm")
        Ok(#(Known(size), body)) ->
          case bit_array.byte_size(body) == size {
            True -> Ok("video/webm")
            False -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn webm_doctype(header: BitArray) -> Bool {
  case header {
    <<0x42, 0x82, rest:bytes>> ->
      case known_body(rest) {
        Ok(#(doctype, _)) -> doctype == <<"webm">>
        Error(Nil) -> False
      }
    _ ->
      case element(header) {
        Ok(rest) -> webm_doctype(rest)
        Error(Nil) -> False
      }
  }
}

fn element(bytes: BitArray) -> Result(BitArray, Nil) {
  use rest <- result.try(element_id(bytes))
  known_body(rest) |> result.map(fn(split) { split.1 })
}

fn known_body(bytes: BitArray) -> Result(#(BitArray, BitArray), Nil) {
  case vint(bytes) {
    Ok(#(Known(size), rest)) ->
      case rest {
        <<body:bytes-size(size), tail:bytes>> -> Ok(#(body, tail))
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn element_id(bytes: BitArray) -> Result(BitArray, Nil) {
  case bytes {
    <<1:size(1), _:size(7), rest:bytes>> -> Ok(rest)
    <<1:size(2), _:size(14), rest:bytes>> -> Ok(rest)
    <<1:size(3), _:size(21), rest:bytes>> -> Ok(rest)
    <<1:size(4), _:size(28), rest:bytes>> -> Ok(rest)
    _ -> Error(Nil)
  }
}

type Size {
  Known(Int)
  Unknown
}

/// every value bit set is EBML's unknown size, not a real length.
fn vint(bytes: BitArray) -> Result(#(Size, BitArray), Nil) {
  case leading(bytes, 0) {
    Ok(length) -> {
      let bits = 7 * length
      case bytes {
        <<_:size(length), value:size(bits), rest:bytes>> ->
          case value == int.bitwise_shift_left(1, bits) - 1 {
            True -> Ok(#(Unknown, rest))
            False -> Ok(#(Known(value), rest))
          }
        _ -> Error(Nil)
      }
    }
    Error(Nil) -> Error(Nil)
  }
}

fn leading(bytes: BitArray, zeros: Int) -> Result(Int, Nil) {
  case bytes {
    _ if zeros >= 8 -> Error(Nil)
    <<_:size(zeros), 1:size(1), _:bits>> -> Ok(zeros + 1)
    _ -> leading(bytes, zeros + 1)
  }
}

/// ogg and webm only give their length after a full parse, which this skips.
pub fn duration_ms(bytes: BitArray) -> Result(Int, Nil) {
  case bytes {
    <<"RIFF":utf8, _:size(32), "WAVE":utf8, chunks:bytes>> ->
      wav_duration(chunks, 0)
    <<
      "fLaC":utf8,
      _:size(32),
      _:size(80),
      rate:size(20),
      _:size(8),
      samples:size(36),
      _:bits,
    >>
      if rate > 0 && samples > 0
    -> Ok(samples * 1000 / rate)
    <<_:size(32), "ftyp":utf8, _:bytes>> ->
      box(bytes, "moov") |> result.try(box(_, "mvhd")) |> result.try(movie)
    _ -> clip_mpeg.duration_ms(bytes)
  }
}

/// data has to come after fmt, or there is no byte rate to divide by.
fn wav_duration(chunks: BitArray, byte_rate: Int) -> Result(Int, Nil) {
  case chunks {
    <<"data":utf8, size:little-size(32), _:bits>> if byte_rate > 0 ->
      Ok(size * 1000 / byte_rate)
    <<kind:bytes-size(4), size:little-size(32), rest:bytes>> ->
      case rest {
        <<body:bytes-size(size), _:bytes-size(size % 2), tail:bytes>> ->
          case kind, body {
            <<"fmt ":utf8>>, <<_:size(64), rate:little-size(32), _:bits>> ->
              wav_duration(tail, rate)
            _, _ -> wav_duration(tail, byte_rate)
          }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn box(bytes: BitArray, kind: String) -> Result(BitArray, Nil) {
  let wanted = <<kind:utf8>>
  case bytes {
    <<1:size(32), found:bytes-size(4), size:size(64), rest:bytes>>
      if size >= 16
    -> box_body(rest, size - 16, found == wanted, kind)
    <<0:size(32), found:bytes-size(4), rest:bytes>> if found == wanted ->
      Ok(rest)
    <<size:size(32), found:bytes-size(4), rest:bytes>> if size >= 8 ->
      box_body(rest, size - 8, found == wanted, kind)
    _ -> Error(Nil)
  }
}

fn box_body(
  rest: BitArray,
  size: Int,
  found: Bool,
  kind: String,
) -> Result(BitArray, Nil) {
  case rest, found {
    <<body:bytes-size(size), _:bytes>>, True -> Ok(body)
    <<_:bytes-size(size), tail:bytes>>, False -> box(tail, kind)
    _, _ -> Error(Nil)
  }
}

fn movie(header: BitArray) -> Result(Int, Nil) {
  let length = case header {
    <<0, _:size(24), _:size(64), scale:size(32), length:size(32), _:bits>> ->
      Ok(#(scale, length, 0xFFFFFFFF))
    <<1, _:size(24), _:size(128), scale:size(32), length:size(64), _:bits>> ->
      Ok(#(scale, length, 0xFFFFFFFFFFFFFFFF))
    _ -> Error(Nil)
  }
  case length {
    Ok(#(scale, length, unknown)) if scale > 0 && length != unknown ->
      Ok(length * 1000 / scale)
    _ -> Error(Nil)
  }
}
