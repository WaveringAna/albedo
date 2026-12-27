//// A fingerprint walks only the parts of a term that may hold an image, so a
//// long history hashes without visiting every row. The walk over the whole
//// term is the reference: generated histories mix rows with and without
//// images, text that spells "image" or "clip", malformed image tuples and
//// images inside maps, at the top level and nested as a notes digest nests
//// them.
////
//// Defect: a skipped part that held an image, such as a pattern without
//// "clip", which leaves a clip's payload unhashed. This module's name spells
//// neither tag, so the payload readers built here do not either.

import albedo_bytes/digest
import albedo_model as types
import albedo_property
import albedo_sdk/image_codec
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option
import qcheck

const payload = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

/// a 20-byte webm: an ebml header naming it, then a segment of padding.
const clip = "GkXfo4dCgoR3ZWJtGFOAZ4PsgQA="

pub fn canonical_matches_the_whole_walk_property_test() -> Nil {
  use #(shape, picks) <- albedo_property.run(
    300,
    qcheck.tuple2(
      qcheck.bounded_int(0, 2),
      qcheck.generic_list(qcheck.bounded_int(0, 10), qcheck.bounded_int(0, 8)),
    ),
  )
  let rows = list.map(picks, part)
  let term = case shape {
    0 -> coerce(rows)
    1 -> coerce(#(rows, 3, "notes about an image"))
    _ -> coerce([coerce(rows), part(3)])
  }
  assert image_codec.canonical(term) == image_codec.walked(term)
}

fn part(pick: Int) -> Dynamic {
  case pick {
    0 -> coerce(types.User("plain words"))
    1 -> coerce(types.User("an image beside a clip"))
    2 -> coerce(types.UserImage("look", [inline()]))
    3 -> coerce(types.UserImage("two", [inline(), stored()]))
    4 -> coerce(types.UserImage("none", []))
    5 -> coerce(types.ToolOutput("c", "out", []))
    6 -> coerce(types.ToolOutput("c", "shot", [stored()]))
    7 -> coerce(types.ToolOutput("c", "film", [sampled_clip()]))
    8 -> coerce(dict.from_list([#(atom.create("k"), stored())]))
    9 -> coerce(#(atom.create("image"), "not", "an image tuple"))
    _ -> coerce(types.Assistant("done"))
  }
}

fn inline() -> types.Image {
  let assert Ok(image) = types.image("image/png", payload, 2, 3, 45)
  image
}

fn stored() -> types.Image {
  let hash = digest.hex(digest.sha256(<<payload:utf8>>))
  let assert Ok(image) =
    types.stored_image("image/png", hash, 60, fn() { Ok(payload) }, 2, 3, 45)
  image
}

fn sampled_clip() -> types.Image {
  let hash = digest.hex(digest.sha256(<<clip:utf8>>))
  let assert Ok(image) =
    types.stored_image("video/webm", hash, 28, fn() { Ok(clip) }, 0, 0, 20)
  let assert Ok(sampled) = types.with_fps(image, option.Some(5.0))
  sampled
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
