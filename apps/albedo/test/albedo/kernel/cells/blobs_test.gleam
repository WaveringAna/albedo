//// e2e cannot make a restart lose chosen parts, so these feed them one at a
//// time: a clip reaches the cell's result whole or as an image error, never
//// in part.

import albedo/kernel as python
import albedo/kernel/protocol/blobs
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo_model as types
import albedo_property
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/string
import qcheck

fn part(
  id: String,
  digest: String,
  index: Int,
  parts: Int,
  data: BitArray,
) -> Dynamic {
  let envelope =
    json.object([
      #("seq", json.int(index + 1)),
      #("ack", json.int(0)),
      #(
        "frame",
        json.object([
          #("type", json.string("blob")),
          #("id", json.string(id)),
          #("digest", json.string(digest)),
          #("part", json.int(index)),
          #("parts", json.int(parts)),
        ]),
      ),
    ])
    |> json.to_string
    |> bit_array.from_string
  let size = bit_array.byte_size(envelope)
  let assert wire.Framed(frame:, ..) =
    wire.decode(<<0, size:size(32), envelope:bits, data:bits>>)
  frame
}

fn done(id: String, images: List(json.Json)) -> kernel_frame.Frame {
  let assert Ok(body) =
    json.object([
      #("type", json.string("done")),
      #("id", json.string(id)),
      #("status", json.string("ok")),
      #("output", json.string("")),
      #("value", json.string("")),
      #("truncated", json.bool(False)),
      #("images", json.preprocessed_array(images)),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  kernel_frame.read(body)
}

fn clip(digest: String) -> json.Json {
  json.object([#("clip", json.string(digest))])
}

pub fn a_clip_missing_its_first_parts_is_an_image_error_test() -> Nil {
  // d1's part 0 was acked before a restart, so the kernel never resends it
  let held =
    blobs.new()
    |> blobs.add(part("c1", "d1", 1, 2, <<"WAVE":utf8>>))
    |> blobs.add(part("c1", "d2", 0, 2, <<"RIFF":utf8>>))
  assert blobs.size(held) == 4
  let #(resolved, _) =
    blobs.resolve(held, done("c1", [clip("d1"), clip("d2")]), fn(_, _) {
      Error("no host media")
    })
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  assert outcome.images == []
  let assert [first, second] = outcome.image_errors
  assert string.starts_with(
    first,
    "image 1: clip d1 did not reach albedo whole",
  )
  assert string.starts_with(
    second,
    "image 2: clip d2 did not reach albedo whole",
  )
}

pub fn held_parts_stay_within_the_outbox_bound_test() -> Nil {
  let chunk = <<0:size(33_554_432)>>
  let held =
    list.repeat(Nil, 17)
    |> list.index_fold(blobs.new(), fn(held, _, index) {
      blobs.add(held, part("c1", "d" <> int.to_string(index), 0, 2, chunk))
    })
  assert blobs.size(held) <= 67_108_864
  let held = blobs.add(held, part("c1", "d16", 1, 2, chunk))
  let #(resolved, _) =
    blobs.resolve(held, done("c1", [clip("d16"), clip("d0")]), fn(_, _) {
      Error("no host media")
    })
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [newest, oldest] = outcome.image_errors
  assert !string.contains(newest, "did not reach")
  assert string.contains(oldest, "clip d0 did not reach albedo whole")
}

pub fn a_video_keeps_the_fps_it_was_shown_at_test() -> Nil {
  let webm = <<
    0x1a, 0x45, 0xdf, 0xa3, 0x87, 0x42, 0x82, 0x84, "webm":utf8, 0x18, 0x53,
    0x80, 0x67, 0x83, 0xec, 0x81, 0x00,
  >>
  let held =
    blobs.new()
    |> blobs.add(part("c1", "d1", 0, 1, webm))
  let shown =
    json.object([#("clip", json.string("d1")), #("fps", json.float(5.0))])
  let inline = fn(data, fps) {
    json.object([
      #("data", json.string(bit_array.base64_encode(data, True))),
      #("fps", fps),
    ])
  }
  let wav = <<
    "RIFF":utf8, 44:little-size(32), "WAVEfmt ":utf8, 16:little-size(32),
    1:little-size(16), 1:little-size(16), 8000:little-size(32),
    16_000:little-size(32), 2:little-size(16), 16:little-size(16), "data":utf8,
    8:little-size(32), 0:size(64),
  >>
  let #(resolved, _) =
    blobs.resolve(
      held,
      done("c1", [
        shown,
        inline(webm, json.int(2)),
        inline(wav, json.float(1.0)),
        inline(webm, json.string("fast")),
      ]),
      fn(_, _) { Error("no host media") },
    )
  let assert Ok(outcome) = decode.run(resolved.body, python.outcome_decoder())
  let assert [first, second] = outcome.images
  assert types.clip_fps(first) == Some(5.0)
  assert types.clip_fps(second) == Some(2.0)
  assert outcome.image_errors
    == ["image 3: only a video takes fps", "image 4: fps must be a number"]
}

/// Two clips of one to three parts, delivered in a generated order with
/// gaps, repeats and restarts, as a reattach that resends some parts does.
fn delivery() -> qcheck.Generator(#(List(Int), List(#(Int, Int)))) {
  // Clip 0 always comes in parts, so parts can go missing or out of order.
  use sizes <- qcheck.bind(
    qcheck.tuple2(qcheck.bounded_int(2, 3), qcheck.bounded_int(1, 3))
    |> qcheck.map(fn(sizes) { [sizes.0, sizes.1] }),
  )
  let sent =
    qcheck.generic_list(
      qcheck.tuple2(qcheck.bounded_int(0, 1), qcheck.bounded_int(0, 2)),
      qcheck.bounded_int(0, 10),
    )
  qcheck.map(sent, fn(sent) { #(sizes, sent) })
}

/// The bytes of part `index` of clip `clip`.
fn bytes_of(clip: Int, index: Int) -> BitArray {
  <<clip, index, clip, index>>
}

/// What the cell's result should show for a clip: the documented rule is
/// that a part out of order drops the clip and part 0 starts it over, so it
/// is whole exactly when its last run from part 0 reached every part.
fn expected(
  parts: Int,
  clip: Int,
  sent: List(#(Int, Int)),
) -> Result(BitArray, Nil) {
  let next =
    list.fold(sent, Error(Nil), fn(next, part) {
      case part {
        #(c, 0) if c == clip -> Ok(1)
        #(c, index) if c == clip ->
          case next {
            Ok(expected) if expected == index -> Ok(index + 1)
            _ -> Error(Nil)
          }
        _ -> next
      }
    })
  case next {
    Ok(got) if got == parts ->
      Ok(bit_array.concat(list.map(int_range(parts), bytes_of(clip, _))))
    _ -> Error(Nil)
  }
}

fn int_range(count: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, count), fn(_, index) { index })
}

pub fn a_clip_is_placed_whole_or_as_an_error_never_in_part_test() -> Nil {
  use #(sizes, sent) <- albedo_property.run(300, delivery())
  let held =
    list.fold(sent, blobs.new(), fn(held, delivered) {
      let #(clip, index) = delivered
      let assert Ok(parts) = list_at(sizes, clip)
      blobs.add(
        held,
        part(
          "c1",
          "d" <> int.to_string(clip),
          index,
          parts,
          bytes_of(clip, index),
        ),
      )
    })
  let #(resolved, held) =
    blobs.resolve(held, done("c1", [clip("d0"), clip("d1")]), fn(_, _) {
      Error("no host media")
    })
  assert blobs.size(held) == 0
  // Each place holds the clip's base64, or an error that says so.
  let placed =
    decode.run(
      resolved.body,
      decode.at(
        ["images"],
        decode.list(
          decode.one_of(
            decode.string
              |> decode.then(fn(text) {
                case bit_array.base64_decode(text) {
                  Ok(data) -> decode.success(Ok(data))
                  Error(Nil) -> decode.failure(Error(Nil), "base64")
                }
              }),
            [
              decode.at(["error"], decode.string)
              |> decode.map(fn(_) { Error(Nil) }),
            ],
          ),
        ),
      ),
    )
  let wanted =
    list.index_map(sizes, fn(parts, clip) { expected(parts, clip, sent) })
  assert placed == Ok(wanted) as string.inspect(#(sizes, sent, placed))
}

fn list_at(items: List(a), index: Int) -> Result(a, Nil) {
  list.drop(items, index) |> list.first
}
