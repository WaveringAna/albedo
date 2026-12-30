//// Stored transcript rows decode, and packed rows encode, exactly as they did
//// under the Erlang codec. `test/fixtures/transcript-codec-golden.txt` holds
//// that codec's output for the inputs and historical rows built here: packed
//// bytes, the repacked form of each decoded row, its class, and the image
//// hashes it references. Regenerate it only from a codec that is known to
//// match the rows earlier daemons wrote.

import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_model as types
import albedo_sdk/image_codec
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option
import gleam/result
import gleam/string

const payload = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const mime = "image/png"

const rows = [
  "single_inline", "single_stored", "tool_three", "stored_list", "bad_size",
  "bad_inline", "short_hash", "bad_replay", "chat_user", "fit_row", "fit_bad",
  "wrong_version", "user_text", "assistant_text", "list_mixed", "list_bad",
]

pub fn packed_rows_are_byte_identical_test() -> Nil {
  let golden = golden()
  let inputs = inputs()
  list.each(inputs, fn(entry) {
    let key = "pack." <> entry.0
    let packed = transcript_codec.pack(entry.1)
    assert #(key, digest.hex(packed)) == #(key, value(golden, key))
    // Every packed row decodes, and packs back to the same bytes.
    let repacked =
      transcript_codec.unpack(packed, read)
      |> result.map(fn(input) { digest.hex(transcript_codec.pack(input)) })
    assert #(key, repacked) == #(key, Ok(digest.hex(packed)))
  })
  assert digest.hex(transcript_codec.pack_fit("note", hash(), stored()))
    == value(golden, "pack_fit")
  let listed =
    list.filter_map(["user", "user_image", "tool_image"], fn(name) {
      list.key_find(inputs, name)
    })
  assert digest.hex(transcript_codec.pack_list(listed))
    == value(golden, "pack_list")
}

pub fn tool_images_elide_as_before_test() -> Nil {
  let golden = golden()
  let inputs = inputs()
  let assert Ok(tool) = list.key_find(inputs, "tool_image")
  let assert Ok(#(id, row, hashes)) =
    transcript_codec.elide_tool_images(transcript_codec.pack(tool))
  assert id == value(golden, "elide.id")
  assert digest.hex(row) == value(golden, "elide.row")
  assert joined(hashes) == value(golden, "elide.hashes")
  let assert Ok(plain) = list.key_find(inputs, "tool_plain")
  assert transcript_codec.elide_tool_images(transcript_codec.pack(plain))
    == Error(Nil)
}

pub fn fingerprints_and_image_store_match_test() -> Nil {
  let golden = golden()
  let term = [
    coerce(types.UserImage("a", [inline()])),
    coerce(dict.from_list([#(atom.create("k"), stored())])),
    coerce(types.ToolOutput("i", "t", [inline(), stored()])),
  ]
  assert digest.hex(
      term_codec.encode_deterministic(image_codec.canonical(term)),
    )
    == value(golden, "canonical")
  let assert Ok(legacy) = bit_array.base16_decode(value(golden, "legacy"))
  assert image_codec.legacy_fingerprint(term)
    == Ok(digest.hex(digest.sha256(legacy)))
  let assert Ok(two) = list.key_find(inputs(), "user_images")
  let #(split, blobs) = image_codec.externalize(two, read)
  assert digest.hex(transcript_codec.pack(split))
    == value(golden, "externalize.row")
  assert joined(list.map(blobs, fn(blob) { blob.0 }))
    == value(golden, "externalize.blobs")
  assert joined(
      image_codec.referenced([<<"xx", hash():utf8, "yy">>], ["nope", hash()]),
    )
    == value(golden, "referenced")
}

pub fn stored_rows_decode_as_before_test() -> Nil {
  let golden = golden()
  list.each(rows, fn(name) {
    let assert Ok(bytes) =
      bit_array.base16_decode(value(golden, "row." <> name))
    let unpacked =
      transcript_codec.unpack(bytes, read)
      |> result.map(fn(input) { digest.hex(transcript_codec.pack(input)) })
    let fit =
      transcript_codec.unpack_fit(bytes, read)
      |> result.map(fn(fit: transcript.ImageFit) {
        digest.hex(transcript_codec.pack_fit(fit.note, fit.source, fit.image))
      })
    let listed =
      transcript_codec.unpack_list(bytes, read)
      |> result.map(fn(inputs) {
        digest.hex(transcript_codec.pack_list(inputs))
      })
    let observed = [
      #("unpack", outcome(unpacked)),
      #("unpack_fit", outcome(fit)),
      #("unpack_list", outcome(listed)),
      #("classify", outcome(transcript_codec.classify(bytes))),
      #("hashes", joined(image_codec.hashes(bytes))),
    ]
    list.each(observed, fn(entry) {
      let key = entry.0 <> "." <> name
      assert #(key, entry.1) == #(key, value(golden, key))
    })
  })
  assert transcript_codec.classify(<<0>>) |> outcome
    == value(golden, "classify.garbage")
}

pub fn stored_images_read_lazily_test() -> Nil {
  let golden = golden()
  let assert Ok(bytes) =
    bit_array.base16_decode(value(golden, "row.single_stored"))
  let assert Ok(types.UserImage(_, [image])) =
    transcript_codec.unpack(bytes, read)
  let assert types.StoredData(stored_hash, 60, reader) = types.image_data(image)
  assert stored_hash == hash()
  assert reader() == Ok(payload)
}

pub fn clips_with_options_take_their_own_layout_test() -> Nil {
  let golden = golden()
  let plain = stored_clip()
  let assert Ok(sampled) = types.with_fps(plain, option.Some(5.0))
  let ref = #(atom.create("stored_data"), clip_hash(), 28)
  let packed_plain =
    transcript_codec.pack(types.ToolOutput("call_4", "shown", [plain]))
  assert packed_plain
    == term_codec.encode(#(
      1,
      #(atom.create("tool_output"), "call_4", "shown", [
        #(atom.create("image"), "video/webm", ref, 0, 0, 20),
      ]),
    ))
  let packed =
    transcript_codec.pack(types.ToolOutput("call_4", "shown", [sampled]))
  assert packed
    == term_codec.encode(#(
      1,
      #(atom.create("tool_output"), "call_4", "shown", [
        #(
          atom.create("clip"),
          "video/webm",
          ref,
          0,
          0,
          20,
          #(atom.create("clip_options"), 5.0),
        ),
      ]),
    ))
  assert digest.hex(packed) == value(golden, "pack.tool_clip_fps")
  let assert Ok(types.ToolOutput(_, _, [loaded])) =
    transcript_codec.unpack(packed, read)
  assert types.clip_fps(loaded) == option.Some(5.0)
  assert transcript_codec.pack(types.ToolOutput("call_4", "shown", [loaded]))
    == packed
  assert image_codec.hashes(packed) == [clip_hash()]
  let assert Ok(#(_, _, [elided])) = transcript_codec.elide_tool_images(packed)
  assert elided == clip_hash()
}

pub fn clip_options_that_cannot_hold_are_refused_test() -> Nil {
  let ref = #(atom.create("stored_data"), clip_hash(), 28)
  let row = fn(mime, options) {
    term_codec.encode(#(
      1,
      #(atom.create("tool_output"), "call_5", "shown", [
        #(atom.create("clip"), mime, ref, 0, 0, 20, options),
      ]),
    ))
  }
  let fps = fn(value) { coerce(#(atom.create("clip_options"), value)) }
  assert transcript_codec.unpack(
      row("video/webm", fps(dynamic.float(5.0))),
      read,
    )
    != Error(Nil)
  assert transcript_codec.unpack(
      row("video/webm", fps(dynamic.float(0.0))),
      read,
    )
    == Error(Nil)
  assert transcript_codec.unpack(
      row("audio/wav", fps(dynamic.float(5.0))),
      read,
    )
    == Error(Nil)
  assert transcript_codec.unpack(row("video/webm", fps(dynamic.int(5))), read)
    == Error(Nil)
  assert transcript_codec.unpack(row("video/webm", dynamic.float(5.0)), read)
    == Error(Nil)
}

pub fn fingerprints_keep_a_clips_options_test() -> Nil {
  let assert Ok(sampled) = types.with_fps(stored_clip(), option.Some(5.0))
  let assert Ok(faster) = types.with_fps(stored_clip(), option.Some(10.0))
  let canonical = fn(image) {
    image_codec.canonical(types.ToolOutput("i", "t", [image]))
  }
  assert canonical(sampled) == canonical(sampled)
  assert canonical(sampled) != canonical(faster)
  assert canonical(sampled) != canonical(stored_clip())
  assert canonical(sampled)
    == coerce(
      #(atom.create("tool_output"), "i", "t", [
        #(
          atom.create("clip"),
          "video/webm",
          #(atom.create("sha256"), clip_hash()),
          0,
          0,
          20,
          #(atom.create("clip_options"), 5.0),
        ),
      ]),
    )
}

/// a 20-byte webm: an ebml header naming it, then a segment of padding.
const clip = "GkXfo4dCgoR3ZWJtGFOAZ4PsgQA="

fn stored_clip() -> types.Image {
  let assert Ok(image) =
    types.stored_image(
      "video/webm",
      clip_hash(),
      28,
      fn() { read(clip_hash()) },
      0,
      0,
      20,
    )
  image
}

fn clip_hash() -> String {
  digest.hex(digest.sha256(<<clip:utf8>>))
}

fn inputs() -> List(#(String, types.Input)) {
  let reasoning =
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("reasoning")),
      #(dynamic.string("id"), dynamic.string("r1")),
    ])
  let chat =
    dynamic.properties([
      #(dynamic.string("role"), dynamic.string("assistant")),
      #(dynamic.string("content"), dynamic.string("x")),
    ])
  [
    #("user", types.User("hello")),
    #("assistant", types.Assistant("done")),
    #("user_image", types.UserImage("look", [inline()])),
    #("user_images", types.UserImage("two", [inline(), stored()])),
    #("tool_plain", types.ToolOutput("call_1", "out", [])),
    #("tool_image", types.ToolOutput("call_2", "shot", [stored()])),
    #(
      "replay_responses",
      types.Replay(types.replay_item(types.Responses, reasoning)),
    ),
    #(
      "replay_chat",
      types.Replay(types.replay_item(types.ChatCompletions, chat)),
    ),
  ]
}

fn inline() -> types.Image {
  let assert Ok(image) = types.image(mime, payload, 2, 3, 45)
  image
}

fn stored() -> types.Image {
  let assert Ok(image) =
    types.stored_image(mime, hash(), 60, fn() { read(hash()) }, 2, 3, 45)
  image
}

fn hash() -> String {
  digest.hex(digest.sha256(<<payload:utf8>>))
}

fn read(key: String) -> Result(String, Nil) {
  case key == hash(), key == clip_hash() {
    True, _ -> Ok(payload)
    _, True -> Ok(clip)
    _, _ -> Error(Nil)
  }
}

fn outcome(result: Result(String, Nil)) -> String {
  result.unwrap(result, "error")
}

pub fn unpack_list_rejects_improper_list_test() -> Nil {
  let assert Ok(packed_row) =
    term_codec.decode_safe(transcript_codec.pack(types.User("hello")))
  let improper = lists_append([packed_row], dynamic.int(42))
  let payload = term_codec.encode(improper)
  assert transcript_codec.unpack_list(payload, read) == Error(Nil)
}

/// A stored row is compressed only when no query scans its bytes, and every
/// decoder reads it as the row it was. A damaged frame is an invalid row.
pub fn stored_rows_read_as_packed_ones_test() -> Nil {
  let long = string.repeat("a long line of output\n", 100)
  let tool = transcript_codec.pack(types.ToolOutput("call", long, []))
  let assert transcript_codec.Stored(frame, option.Some(size)) =
    transcript_codec.store(tool)
  assert size == bit_array.byte_size(tool)
  assert bit_array.byte_size(frame) < size
  assert transcript_codec.stored_row(frame) == Ok(tool)
  assert transcript_codec.unpack(frame, read)
    == Ok(types.ToolOutput("call", long, []))
  assert transcript_codec.classify(frame) == Ok("other")
  assert transcript_codec.unpack_fit(frame, read) == Error(Nil)

  let assert Ok(cut) = bit_array.slice(frame, 0, bit_array.byte_size(frame) - 1)
  assert transcript_codec.unpack(cut, read) == Error(Nil)
  assert transcript_codec.unpack(<<frame:bits, 0>>, read) == Error(Nil)
  let assert <<_, rest:bytes>> = frame
  assert transcript_codec.unpack(<<0, rest:bits>>, read) == Error(Nil)

  list.each(
    [
      transcript_codec.pack(types.User("short")),
      transcript_codec.pack(types.ToolOutput("call", long, [stored()])),
      transcript_codec.pack(types.UserImage(long, [inline()])),
      transcript_codec.pack(types.User(long <> "stored_data")),
      transcript_codec.pack_fit(long, hash(), stored()),
    ],
    fn(row) {
      assert transcript_codec.store(row)
        == transcript_codec.Stored(row, option.None)
    },
  )
}

@external(erlang, "lists", "append")
fn lists_append(head: List(Dynamic), tail: Dynamic) -> Dynamic

fn joined(hashes: List(String)) -> String {
  case hashes {
    [] -> "-"
    _ -> string.join(hashes, ",")
  }
}

fn golden() -> Dict(String, String) {
  let assert Ok(text) = read_file("test/fixtures/transcript-codec-golden.txt")
  let assert Ok(text) = bit_array.to_string(text)
  text
  |> string.split("\n")
  |> list.filter_map(string.split_once(_, " "))
  |> dict.from_list
}

fn value(golden: Dict(String, String), key: String) -> String {
  let assert Ok(found) = dict.get(golden, key) as key
  found
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> Dynamic
