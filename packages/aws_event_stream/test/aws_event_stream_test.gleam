//// Binary framing failures depend on TCP segmentation and corrupt bytes;
//// daemon E2E cannot deterministically explore every split or typed header.
//// These tests drive the public decoder with independently CRC-framed fixtures.

import albedo_property
import aws_event_stream as eventstream
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleeunit
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

@external(erlang, "erlang", "crc32")
fn crc32(bytes: BitArray) -> Int

fn frame(headers: BitArray, payload: BitArray) -> BitArray {
  let prelude = <<
    { bit_array.byte_size(headers) + bit_array.byte_size(payload) + 16 }:size(32),
    { bit_array.byte_size(headers) }:size(32),
  >>
  let content = <<
    prelude:bits,
    { crc32(prelude) }:size(32),
    headers:bits,
    payload:bits,
  >>
  <<content:bits, { crc32(content) }:size(32)>>
}

fn text_header(name: String, value: String) -> BitArray {
  let name_bytes = bit_array.from_string(name)
  let value_bytes = bit_array.from_string(value)
  <<
    { bit_array.byte_size(name_bytes) },
    name_bytes:bits,
    7,
    { bit_array.byte_size(value_bytes) }:size(16),
    value_bytes:bits,
  >>
}

fn payload() -> BitArray {
  bit_array.from_string("{\"text\":\"fox 🦊 café\"}")
}

fn event() -> BitArray {
  frame(
    bit_array.concat([
      text_header(":message-type", "event"),
      text_header(":event-type", "contentBlockDelta"),
      text_header(":content-type", "application/json"),
    ]),
    payload(),
  )
}

fn decode(
  bytes: BitArray,
) -> Result(List(eventstream.Message), eventstream.FrameError) {
  use #(decoder, messages) <- result.try(eventstream.feed(
    eventstream.new(),
    bytes,
  ))
  use _ <- result.try(eventstream.finish(decoder))
  Ok(messages)
}

fn check_message(message: eventstream.Message) -> Nil {
  assert eventstream.string_header(message, ":message-type") == Ok("event")
  assert eventstream.string_header(message, ":event-type")
    == Ok("contentBlockDelta")
  assert eventstream.string_header(message, ":content-type")
    == Ok("application/json")
  assert message.payload == payload()
  assert eventstream.payload_text(message) == Ok("{\"text\":\"fox 🦊 café\"}")
}

pub fn every_nonempty_incomplete_prefix_fails_at_eof_test() -> Nil {
  let bytes = event()
  int.range(1, bit_array.byte_size(bytes), with: Nil, run: fn(_, length) {
    let assert <<prefix:bytes-size(length), _:bytes>> = bytes
    let assert Ok(#(decoder, [])) = eventstream.feed(eventstream.new(), prefix)
    assert result.is_error(eventstream.finish(decoder))
  })
  assert eventstream.finish(eventstream.new()) == Ok(Nil)
}

pub fn lengths_and_budget_fail_before_receiving_frame_body_test() -> Nil {
  let cases = [
    #(0, 0),
    #(15, 0),
    #(16, 1),
    #(16_777_217, 0),
    #(200_000, 131_073),
  ]
  list.each(cases, fn(pair) {
    let prelude = <<pair.0:size(32), pair.1:size(32)>>
    assert result.is_error(
      eventstream.feed(eventstream.new(), <<
        prelude:bits,
        { crc32(prelude) }:size(32),
      >>),
    )
  })
  let bytes = event()
  let assert <<prelude:bytes-size(12), _:bytes>> = bytes
  assert result.is_error(eventstream.feed(
    eventstream.new_with_limit(16),
    prelude,
  ))
  let assert Ok(#(decoder, [message])) =
    eventstream.feed(
      eventstream.new_with_limit(bit_array.byte_size(bytes)),
      bytes,
    )
  check_message(message)
  assert eventstream.finish(decoder) == Ok(Nil)
  assert result.is_error(eventstream.feed(eventstream.new(), <<1:size(1)>>))
}

pub fn all_header_types_keep_signed_values_and_opaque_binary_data_test() -> Nil {
  let headers = <<
    1, 97, 0, 1, 98, 1, 1, 99, 2, -128:size(8), 1, 100, 3, -32_768:size(16), 1,
    101, 4, -2_147_483_648:size(32), 1, 102, 5,
    -9_223_372_036_854_775_808:size(64), 1, 103, 6, 3:size(16), 0, 255, 1, 1,
    104, 7, 0:size(16), 1, 105, 8, -1:size(64), 1, 106, 9, 0:size(128),
  >>
  let assert Ok([message]) = decode(frame(headers, <<>>))
  assert message.headers
    == [
      #("a", eventstream.HeaderBool(True)),
      #("b", eventstream.HeaderBool(False)),
      #("c", eventstream.HeaderByte(-128)),
      #("d", eventstream.HeaderShort(-32_768)),
      #("e", eventstream.HeaderInt(-2_147_483_648)),
      #("f", eventstream.HeaderLong(-9_223_372_036_854_775_808)),
      #("g", eventstream.HeaderBytes(<<0, 255, 1>>)),
      #("h", eventstream.HeaderString("")),
      #("i", eventstream.HeaderTimestamp(-1)),
      #("j", eventstream.HeaderUuid(<<0:size(128)>>)),
    ]
  assert eventstream.string_header(message, "a")
    == Error(eventstream.NotAString("a"))
  assert eventstream.string_header(message, "missing")
    == Error(eventstream.MissingHeader("missing"))
}

pub fn malformed_headers_cannot_hide_behind_valid_crcs_test() -> Nil {
  let truncated = eventstream.TruncatedHeaderValue
  let malformed = [
    #(<<0, 0>>, eventstream.TruncatedHeaderName),
    #(<<1>>, eventstream.TruncatedHeaderName),
    #(<<1, 97>>, eventstream.TruncatedHeaderName),
    #(<<1, 97, 10>>, eventstream.UnknownHeaderType(10)),
    #(<<1, 97, 2>>, truncated),
    #(<<1, 97, 3, 0>>, truncated),
    #(<<1, 97, 4, 0, 0, 0>>, truncated),
    #(<<1, 97, 5, 0>>, truncated),
    #(<<1, 97, 6, 0>>, truncated),
    #(<<1, 97, 6, 0, 2, 1>>, truncated),
    #(<<1, 97, 7, 0, 2, 1>>, truncated),
    #(<<1, 97, 8, 0>>, truncated),
    #(<<1, 97, 9, 0>>, truncated),
    #(<<1, 255, 0>>, eventstream.HeaderNameNotUtf8),
    #(<<1, 97, 7, 0, 1, 255>>, eventstream.StringHeaderNotUtf8),
    #(<<1, 97, 0, 1, 97, 1>>, eventstream.DuplicateHeader("a")),
  ]
  list.each(malformed, fn(fixture) {
    assert decode(frame(fixture.0, <<>>)) == Error(fixture.1)
  })
}

pub fn payload_utf8_validation_is_explicit_and_strict_test() -> Nil {
  list.each([<<255>>, <<0xED, 0xA0, 0x80>>, <<0xF0, 0x9F, 0xA6>>], fn(payload) {
    let assert Ok([message]) = decode(frame(<<>>, payload))
    assert result.is_error(eventstream.payload_text(message))
  })
  let assert Ok([message]) = decode(frame(<<>>, <<>>))
  assert eventstream.payload_text(message) == Ok("")
}

// ---- properties ---------------------------------------------------------------

type Event {
  Event(headers: List(#(String, String)), payload: BitArray)
}

/// Any frames, cut anywhere, including inside the prelude, a header, a
/// UTF-8 sequence or the trailer, decode to the same messages in order.
pub fn frames_decode_the_same_at_any_chunking_test() -> Nil {
  use #(events, cuts) <- albedo_property.run(
    300,
    qcheck.tuple2(events(), cuts()),
  )
  let bytes = encode(events)
  let #(decoder, messages) =
    list.fold(pieces(bytes, cuts), #(eventstream.new(), []), fn(state, piece) {
      let assert Ok(#(decoder, new)) = eventstream.feed(state.0, piece)
      #(decoder, list.append(state.1, new))
    })
  assert eventstream.finish(decoder) == Ok(Nil)
  assert list.map(messages, fn(message) {
      #(
        list.map(message.headers, fn(header) {
          let assert eventstream.HeaderString(value) = header.1
          #(header.0, value)
        }),
        message.payload,
      )
    })
    == list.map(events, fn(event) { #(event.headers, event.payload) })
}

/// A stream with any one bit flipped never decodes in full: a CRC, a length
/// or a header check fails, or the stream ends inside a frame.
pub fn any_flipped_bit_is_refused_test() -> Nil {
  use #(events, position) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.map(events(), fn(events) {
        case events {
          [] -> [Event([], <<1>>)]
          _ -> events
        }
      }),
      qcheck.small_non_negative_int(),
    ),
  )
  let bytes = encode(events)
  let bit = position % { bit_array.byte_size(bytes) * 8 }
  let assert <<before:bits-size(bit), flipped:size(1), after:bits>> = bytes
  let broken = <<before:bits, { 1 - flipped }:size(1), after:bits>>
  assert result.is_error(decode(broken))
    as "a stream with a flipped bit decoded"
}

/// No bytes crash the decoder or make it hang.
pub fn arbitrary_bytes_never_crash_the_decoder_test() -> Nil {
  use bytes <- albedo_property.run(
    300,
    qcheck.from_generators(qcheck.byte_aligned_bit_array(), [
      qcheck.map2(events(), qcheck.byte_aligned_bit_array(), fn(events, tail) {
        bit_array.append(encode(events), tail)
      }),
    ]),
  )
  let _ = decode(bytes)
  let _ = eventstream.feed(eventstream.new_with_limit(16), bytes)
  Nil
}

fn encode(events: List(Event)) -> BitArray {
  events
  |> list.map(fn(event) {
    frame(
      bit_array.concat(
        list.map(event.headers, fn(header) { text_header(header.0, header.1) }),
      ),
      event.payload,
    )
  })
  |> bit_array.concat
}

fn pieces(bytes: BitArray, cuts: List(Int)) -> List(BitArray) {
  case cuts {
    [] -> [bytes]
    [size, ..rest] -> {
      let total = bit_array.byte_size(bytes)
      case size >= total {
        True -> [bytes]
        False -> {
          let assert Ok(head) = bit_array.slice(bytes, 0, size)
          let assert Ok(tail) = bit_array.slice(bytes, size, total - size)
          [head, ..pieces(tail, rest)]
        }
      }
    }
  }
}

fn events() -> Generator(List(Event)) {
  qcheck.generic_list(
    qcheck.map2(
      qcheck.generic_list(
        qcheck.tuple2(
          one_of([":message-type", ":event-type", ":content-type", "x"]),
          one_of(["event", "contentBlockDelta", "café 🦊", ""]),
        ),
        qcheck.bounded_int(0, 3),
      ),
      qcheck.generic_byte_aligned_bit_array(
        values_from: qcheck.bounded_int(0, 255),
        byte_size_from: qcheck.bounded_int(0, 40),
      ),
      fn(headers, payload) {
        // A message names each header once.
        Event(dedupe(headers), payload)
      },
    ),
    qcheck.bounded_int(0, 4),
  )
}

fn dedupe(headers: List(#(String, String))) -> List(#(String, String)) {
  list.fold(headers, [], fn(kept: List(#(String, String)), header) {
    case list.any(kept, fn(other) { other.0 == header.0 }) {
      True -> kept
      False -> [header, ..kept]
    }
  })
  |> list.reverse
}

fn cuts() -> Generator(List(Int)) {
  qcheck.generic_list(
    qcheck.from_generators(qcheck.bounded_int(1, 3), [qcheck.bounded_int(1, 60)]),
    qcheck.bounded_int(0, 30),
  )
}

fn one_of(values: List(String)) -> Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
