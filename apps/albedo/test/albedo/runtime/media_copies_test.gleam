import albedo/records/history/conversation
import albedo/records/storage/images as stored_images
import albedo/runtime
import albedo/runtime/request/media_copies
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_env
import albedo_file
import albedo_model as types
import albedo_property
import albedo_sdk/image
import albedo_sdk/store
import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck
import sqlight

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> a

/// the sleep holds the first encode open for the second request
const ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
echo run >> \"$tools/calls\"
sleep 1
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

const stopped_ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
echo run >> \"$tools/calls\"
[ -f \"$tools/die\" ] && kill -9 $$
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

const heard = "[1 clip(s) sent re-encoded as 16 kHz mono MP3]"

/// the sleep makes the encodes overlap, or the peak count proves nothing
const counting_ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
touch \"$tools/running.$$\"
ls \"$tools\" | grep -c '^running\\.' >> \"$tools/peaks\"
sleep 1
rm \"$tools/running.$$\"
for out; do :; done
cp \"$tools/encoded.mp3\" \"$out\"
"

pub fn requests_wanting_one_copy_encode_it_once_test() -> Nil {
  use ledger, tools <- with_ffmpeg(ffmpeg)
  let sent = process.new_subject()
  list.each([1, 2], fn(_) {
    process.spawn(fn() { process.send(sent, hear(ledger)) })
  })
  let assert Ok(first) = process.receive(sent, 10_000)
  let assert Ok(second) = process.receive(sent, 10_000)

  let assert [types.UserImage(text, [copy])] = first
  assert first == second
  assert string.ends_with(text, heard)
  assert types.image_meta(copy).0 == "audio/mpeg"
  assert calls(tools) == 1
}

pub fn an_encode_cut_short_is_tried_again_later_test() -> Nil {
  use ledger, tools <- with_ffmpeg(stopped_ffmpeg)
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/die", <<>>)
  let assert [types.UserImage("hear", [original])] = hear(ledger)
  assert types.image_meta(original).0 == "audio/wav"
  let assert [types.UserImage("hear", _)] = hear(ledger)
  assert calls(tools) == 1

  albedo_file.delete(tools <> "/die")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE image_copies SET retry_at=0 WHERE retry_at IS NOT NULL",
      [],
    )
  let assert [types.UserImage(text, [copy])] = hear(ledger)
  assert string.ends_with(text, heard)
  assert types.image_meta(copy).0 == "audio/mpeg"
  assert calls(tools) == 2
}

pub fn encodes_take_turns_past_a_bound_test() -> Nil {
  use ledger, tools <- with_ffmpeg(counting_ffmpeg)
  let sent = process.new_subject()
  list.each(lengths, fn(samples) {
    process.spawn(fn() { process.send(sent, hear_clip(ledger, samples)) })
  })
  list.each(lengths, fn(_) {
    let assert Ok([types.UserImage(text, _)]) = process.receive(sent, 20_000)
    assert string.ends_with(text, heard)
  })
  let assert Ok(peaks) = albedo_file.read(tools <> "/peaks")
  let assert Ok(peaks) = bit_array.to_string(peaks)
  let peaks =
    string.split(string.trim(peaks), "\n")
    |> list.filter_map(fn(line) { int.parse(string.trim(line)) })
  assert list.length(peaks) == 4
  assert list.all(peaks, fn(peak) { peak <= 2 })
}

pub fn a_cached_picture_fit_needs_no_original_payload_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(Nil) = conversation.initialise(ledger)
  let source = "original"
  let payload =
    "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAEElEQVR4nGNoYFBwAKIGBgAsBwODBHC/ugAAAABJRU5ErkJggg=="
  let assert Ok(bytes) = bit_array.base64_decode(payload)
  let assert Ok(Nil) =
    store_fixture.write(ledger, "INSERT INTO images(hash,data) VALUES(?,?)", [
      sqlight.text(source),
      sqlight.blob(<<>>),
    ])
  let assert Ok(Nil) =
    stored_images.save_copy(
      ledger,
      source,
      "1:fit:2000",
      Ok(stored_images.Derived("image/png", bytes, 2, 3)),
      None,
    )
  let assert Ok(original) =
    types.stored_image(
      "image/png",
      source,
      200,
      fn() { Error(Nil) },
      2400,
      40,
      149,
    )
  let limits = types.ImageLimits(..types.any_images, max_edge: 2000)
  let assert [types.UserImage(_, [copy])] =
    media_copies.apply(ledger, limits, [types.UserImage("look", [original])])
  assert types.image_meta(copy)
    == #("image/png", 2, 3, bit_array.byte_size(bytes))
  let assert types.StoredData(read:, ..) = types.image_data(copy)
  assert read() == Ok(payload)
  runtime.stop(host)
  scratch.remove_database(path)
}

fn with_ffmpeg(script: String, body: fn(store.Store, String) -> Nil) -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  // copies reference their source image, so the sources are stored first
  list.each(lengths, fn(samples) {
    let assert Ok(Nil) =
      store_fixture.write(ledger, "INSERT INTO images(hash,data) VALUES(?,?)", [
        sqlight.text(types.image_identity(clip(samples))),
        sqlight.blob(wav(samples)),
      ])
  })
  let tools = path <> "-tools"
  albedo_file.ensure_parent(tools <> "/ffmpeg")
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/ffmpeg", <<script:utf8>>)
  let _ = change_mode(tools <> "/ffmpeg", 0o755)
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/encoded.mp3", mp3(3))
  let previous = albedo_env.get("PATH")
  albedo_env.set("PATH", tools <> ":" <> previous)
  body(ledger, tools)
  albedo_env.set("PATH", previous)
  scratch.remove_database(path)
}

/// over media_copies' `smallest`, or the clip is never encoded
fn hear(ledger: store.Store) -> List(types.Input) {
  hear_clip(ledger, 200_000)
}

fn hear_clip(ledger: store.Store, samples: Int) -> List(types.Input) {
  let limits =
    types.ImageLimits(
      ..types.any_images,
      media: types.gemini_clips,
      fidelity: types.Fidelity(
        ..types.full_fidelity,
        audio: Some(types.AudioCopy(["audio/wav"], 16_000, 32)),
      ),
    )
  media_copies.apply(ledger, limits, [types.UserImage("hear", [clip(samples)])])
}

/// a sample apart, so each one hashes to its own clip
const lengths = [200_000, 200_001, 200_002, 200_003]

fn clip(samples: Int) -> types.Image {
  let assert Ok(clip) =
    image.media_from_base64(bit_array.base64_encode(wav(samples), True))
  clip
}

fn calls(tools: String) -> Int {
  let assert Ok(calls) = albedo_file.read(tools <> "/calls")
  let assert Ok(calls) = bit_array.to_string(calls)
  list.length(string.split(calls, "\n")) - 1
}

fn mp3(frames: Int) -> BitArray {
  list.repeat(<<0xff, 0xfb, 0x90, 0x64, 0:size(3304)>>, frames)
  |> bit_array.concat
}

fn wav(samples: Int) -> BitArray {
  let data = 2 * samples
  <<
    "RIFF":utf8,
    { 36 + data }:little-size(32),
    "WAVEfmt ":utf8,
    16:little-size(32),
    1:little-size(16),
    1:little-size(16),
    8000:little-size(32),
    16_000:little-size(32),
    2:little-size(16),
    16:little-size(16),
    "data":utf8,
    data:little-size(32),
    0:size({ data * 8 }),
  >>
}

// Copies over generated requests ---------------------------------------------

/// what each encode does is the file `mode`: a copy, a kill, or a copy too
/// large to be worth sending
const scripted_ffmpeg =
  "#!/bin/sh
tools=$(dirname \"$0\")
echo run >> \"$tools/calls\"
mode=$(cat \"$tools/mode\" 2>/dev/null)
[ \"$mode\" = die ] && kill -9 $$
for out; do :; done
if [ \"$mode\" = large ]; then cp \"$tools/large.mp3\" \"$out\"; else cp \"$tools/encoded.mp3\" \"$out\"; fi
"

type Mode {
  Copies
  Dies
  TooLarge
}

type Op {
  /// a request sends clip `clip` to model `model`
  Hear(clip: Int, model: Int)
  /// later encodes behave like this
  Set(mode: Mode)
  /// the ten minutes before an interrupted encode is retried pass
  Expire
}

type Copy {
  Copied
  /// encoded, but no smaller: the original is sent from now on
  Kept
  /// cut short: the original is sent until the retry time
  Waiting
}

/// two models that take MP3 copies at different rates, and one that copies
/// only FLAC, so a WAV goes to it as it is
fn model_limits(model: Int) -> types.ImageLimits {
  let audio = case model {
    0 -> types.AudioCopy(["audio/wav"], 16_000, 32)
    1 -> types.AudioCopy(["audio/wav"], 24_000, 64)
    _ -> types.AudioCopy(["audio/flac"], 16_000, 32)
  }
  types.ImageLimits(
    ..types.any_images,
    media: types.gemini_clips,
    fidelity: types.Fidelity(..types.full_fidelity, audio: Some(audio)),
  )
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.from_weighted_generators(
    #(5, {
      use clip <- qcheck.bind(qcheck.bounded_int(0, 1))
      use model <- qcheck.map(qcheck.bounded_int(0, 2))
      Hear(clip, model)
    }),
    [
      #(
        2,
        qcheck.from_generators(qcheck.return(Set(Copies)), [
          qcheck.return(Set(Dies)),
          qcheck.return(Set(TooLarge)),
        ]),
      ),
      #(1, qcheck.return(Expire)),
    ],
  )
}

pub fn each_clip_is_copied_once_per_model_profile_test() -> Nil {
  use ledger, tools <- with_ffmpeg(scripted_ffmpeg)
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/large.mp3", mp3(1000))
  use ops <- albedo_property.run(
    40,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(1, 14)),
  )
  // each case starts with no copies, no encodes, and copies that work
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DELETE FROM image_copies", [])
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/calls", <<>>)
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/mode", <<"copy">>)
  list.fold(ops, #(dict.new(), Copies, 0), fn(state, op) {
    let #(copies, mode, encodes) = state
    case op {
      Set(mode) -> {
        let name = case mode {
          Copies -> "copy"
          Dies -> "die"
          TooLarge -> "large"
        }
        let assert Ok(Nil) =
          albedo_file.write_private(tools <> "/mode", <<name:utf8>>)
        #(copies, mode, encodes)
      }
      Expire -> {
        let assert Ok(Nil) =
          store_fixture.write(
            ledger,
            "UPDATE image_copies SET retry_at=0 WHERE retry_at IS NOT NULL",
            [],
          )
        #(dict.filter(copies, fn(_, copy) { copy != Waiting }), mode, encodes)
      }
      Hear(index, model) -> {
        let samples = case index {
          0 -> 200_000
          _ -> 200_001
        }
        let #(copies, encodes, sent_copy) =
          predict_copy(copies, mode, encodes, index, model)
        let assert [types.UserImage(text, [sent])] =
          media_copies.apply(ledger, model_limits(model), [
            types.UserImage("hear", [clip(samples)]),
          ])
        #(types.image_meta(sent).0, string.contains(text, "re-encoded"))
        |> should_equal(case sent_copy {
          True -> #("audio/mpeg", True)
          False -> #("audio/wav", False)
        })
        calls(tools) |> should_equal(encodes)
        #(copies, mode, encodes)
      }
    }
  })
  Nil
}

fn should_equal(a: a, b: a) -> Nil {
  assert a == b
}

/// a copy that saved nothing is final: the original goes from then on, and
/// only an encode cut short is tried again
pub fn only_an_interrupted_encode_is_tried_again_test() -> Nil {
  use ledger, tools <- with_ffmpeg(scripted_ffmpeg)
  let assert Ok(Nil) =
    albedo_file.write_private(tools <> "/large.mp3", mp3(1000))
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/mode", <<"large">>)
  let sent = fn() {
    let assert [types.UserImage(_, [sent])] =
      media_copies.apply(ledger, model_limits(0), [
        types.UserImage("hear", [clip(200_000)]),
      ])
    types.image_meta(sent).0
  }
  sent() |> should_equal("audio/wav")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE image_copies SET retry_at=0 WHERE retry_at IS NOT NULL",
      [],
    )
  let assert Ok(Nil) = albedo_file.write_private(tools <> "/mode", <<"copy">>)
  sent() |> should_equal("audio/wav")
  calls(tools) |> should_equal(1)
}

fn predict_copy(
  copies: dict.Dict(#(Int, Int), Copy),
  mode: Mode,
  encodes: Int,
  index: Int,
  model: Int,
) -> #(dict.Dict(#(Int, Int), Copy), Int, Bool) {
  case model {
    2 -> #(copies, encodes, False)
    _ ->
      case dict.get(copies, #(index, model)) {
        Ok(Copied) -> #(copies, encodes, True)
        Ok(_) -> #(copies, encodes, False)
        Error(Nil) -> {
          let made = case mode {
            Copies -> Copied
            Dies -> Waiting
            TooLarge -> Kept
          }
          #(
            dict.insert(copies, #(index, model), made),
            encodes + 1,
            made == Copied,
          )
        }
      }
  }
}
