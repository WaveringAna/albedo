//// a copy is keyed by its payload and profile. a failed or no smaller one is
//// kept too. a payload is not encoded twice, and an encode cut short is tried
//// again after ten minutes.

import albedo/records/storage/images as stored_images
import albedo_clock
import albedo_image
import albedo_model as types
import albedo_process/lock
import albedo_sdk/image as pictures
import albedo_sdk/renderer
import albedo_sdk/store
import albedo_sdk/transcode
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const smallest = 262_144

const retry_ms = 600_000

/// A model switch can ask for a copy of every attachment in history.
const encoders = 2

/// bump this with the encoder arguments, or old copies are reused.
const version = "1"

type Copying {
  Copying(source: String, profile: String)
}

type Encoder {
  Encoder(slot: Int)
}

type Plan {
  Plan(profile: String, description: String, encoding: Encoding)
}

type Encoding {
  FitPicture(edge: Int)
  EncodeClip(
    mime_type: String,
    encode: fn(BitArray) -> Result(BitArray, transcode.Failure),
  )
}

pub fn apply(
  ledger: store.Store,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> List(types.Input) {
  list.map(inputs, fn(input) {
    case input {
      types.UserImage(text, images) ->
        case swap(ledger, limits, images) {
          #([], note) -> types.User(text <> note)
          #(images, note) -> types.UserImage(text <> note, images)
        }
      types.ToolOutput(id, output, images) -> {
        let #(images, note) = swap(ledger, limits, images)
        types.ToolOutput(id, output <> note, images)
      }
      _ -> input
    }
  })
}

/// only looks up copies already made. summing a whole history never encodes.
pub fn held(
  ledger: store.Store,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> Int {
  list.fold(inputs, 0, fn(total, input) {
    case types.readable_input(limits, input) {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) ->
        list.fold(images, total, fn(total, image) {
          case types.media_kind(image) {
            types.Picture -> total
            _ -> total + sent_size(ledger, limits, image)
          }
        })
      _ -> total
    }
  })
}

fn sent_size(
  ledger: store.Store,
  limits: types.ImageLimits,
  image: types.Image,
) -> Int {
  let copied = case types.image_data(image), plan(limits, image) {
    types.StoredData(hash:, ..), Some(plan) ->
      case stored_images.copy(ledger, hash, plan.profile) {
        Ok(Some(stored_images.Copied(bytes:, ..))) -> Some(base64_size(bytes))
        _ -> None
      }
    _, _ -> None
  }
  option.unwrap(copied, types.image_size(image))
}

fn swap(
  ledger: store.Store,
  limits: types.ImageLimits,
  images: List(types.Image),
) -> #(List(types.Image), String) {
  let #(copied, images) =
    list.fold(images, #([], []), fn(acc, image) {
      let #(notes, kept) = acc
      case plan(limits, image) {
        None -> #(notes, [image, ..kept])
        Some(plan) ->
          case copy(ledger, image, plan), plan.encoding {
            Ok(copy), _ -> #([plan.description, ..notes], [copy, ..kept])
            Error(Nil), EncodeClip(..) -> #(notes, [image, ..kept])
            Error(Nil), FitPicture(edge) -> #(
              [
                " picture(s) omitted: could not fit within "
                  <> int.to_string(edge)
                  <> " px",
                ..notes
              ],
              kept,
            )
          }
      }
    })
  let note =
    copied
    |> list.fold(dict.new(), fn(counts, description) {
      dict.upsert(counts, description, fn(count) { option.unwrap(count, 0) + 1 })
    })
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(entry) { "\n[" <> int.to_string(entry.1) <> entry.0 <> "]" })
    |> string.concat
  #(list.reverse(images), note)
}

fn plan(limits: types.ImageLimits, image: types.Image) -> Option(Plan) {
  let #(mime_type, width, height, bytes) = types.image_meta(image)
  let fidelity = limits.fidelity
  let readable = list.contains(limits.media, mime_type)
  case types.media_kind(image), fidelity.audio, fidelity.video {
    types.Picture, _, _ if width > limits.max_edge || height > limits.max_edge ->
      Some(picture_plan(limits.max_edge))
    _, _, _ if !readable || bytes < smallest -> None
    types.Audio, Some(audio), _ -> plan_audio(limits, mime_type, audio)
    types.Video, _, Some(video) -> plan_video(limits, image, video)
    _, _, _ -> None
  }
}

fn picture_plan(max_edge: Int) -> Plan {
  let edge = int.to_string(max_edge)
  Plan(
    profile: version <> ":fit:" <> edge,
    description: " picture(s) scaled to fit within " <> edge <> " px",
    encoding: FitPicture(max_edge),
  )
}

fn plan_audio(
  limits: types.ImageLimits,
  mime_type: String,
  audio: types.AudioCopy,
) -> Option(Plan) {
  use <- bool.guard(
    !list.contains(audio.sources, mime_type)
      || !list.contains(limits.media, "audio/mpeg"),
    None,
  )
  Some(Plan(
    profile: string.join([version, "mp3", ..sound_profile(audio)], ":"),
    description: " clip(s) sent re-encoded as " <> sound(audio) <> " MP3",
    encoding: EncodeClip("audio/mpeg", transcode.audio(_, audio)),
  ))
}

fn plan_video(
  limits: types.ImageLimits,
  image: types.Image,
  video: types.VideoCopy,
) -> Option(Plan) {
  use <- bool.guard(!list.contains(limits.media, "video/mp4"), None)
  let fps = option.unwrap(types.clip_fps(image), video.fps)
  Some(Plan(
    profile: string.join(
      [
        version,
        "mp4",
        int.to_string(video.edge),
        float.to_string(fps),
        ..sound_profile(video.audio)
      ],
      ":",
    ),
    description: " clip(s) sent re-encoded as H.264 MP4 at "
      <> types.decimal(fps)
      <> " fps within "
      <> int.to_string(video.edge)
      <> " px, with "
      <> sound(video.audio)
      <> " sound",
    encoding: EncodeClip("video/mp4", transcode.video(_, video, fps)),
  ))
}

fn sound_profile(audio: types.AudioCopy) -> List(String) {
  [int.to_string(audio.rate), int.to_string(audio.kbps)]
}

fn sound(audio: types.AudioCopy) -> String {
  types.decimal(int.to_float(audio.rate) /. 1000.0) <> " kHz mono"
}

fn copy(
  ledger: store.Store,
  image: types.Image,
  plan: Plan,
) -> Result(types.Image, Nil) {
  let source = types.image_identity(image)
  case stored_images.copy(ledger, source, plan.profile) {
    Ok(Some(found)) -> copied(ledger, image, source, plan, found)
    Ok(None) -> new_copy(ledger, image, source, plan)
    Error(_) -> Error(Nil)
  }
}

fn new_copy(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
) -> Result(types.Image, Nil) {
  case plan.encoding {
    FitPicture(edge) -> {
      use <- bool.guard(!renderer.available(), Error(Nil))
      case stored_images.copy_source_exists(ledger, source) {
        True -> store_and_read(ledger, image, source, plan)
        False -> fit_ephemeral(image, source, plan.profile, edge)
      }
    }
    EncodeClip(..) -> {
      use <- bool.guard(!transcode.available(), Error(Nil))
      store_and_read(ledger, image, source, plan)
    }
  }
}

fn store_and_read(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
) -> Result(types.Image, Nil) {
  make(ledger, image, source, plan)
  case stored_images.copy(ledger, source, plan.profile) {
    Ok(Some(found)) -> copied(ledger, image, source, plan, found)
    _ -> Error(Nil)
  }
}

fn fit_ephemeral(
  image: types.Image,
  source: String,
  profile: String,
  edge: Int,
) -> Result(types.Image, Nil) {
  lock.hold(
    encoder_slot(source, profile),
    lock.Within(renderer.timeout_ms),
    fn() {
      use bytes <- result.try(payload(image))
      use fitted <- result.try(
        fit_picture(bytes, edge) |> result.replace_error(Nil),
      )
      let size = bit_array.byte_size(fitted.data)
      types.image(
        fitted.mime_type,
        bit_array.base64_encode(fitted.data, True),
        fitted.width,
        fitted.height,
        size,
      )
      |> result.replace_error(Nil)
    },
  )
  |> result.flatten
}

fn copied(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
  found: stored_images.Copy,
) -> Result(types.Image, Nil) {
  case found {
    stored_images.Uncopied(_) -> Error(Nil)
    stored_images.Copied(mime_type, hash, bytes, width, height) ->
      types.stored_image(
        mime_type,
        hash,
        base64_size(bytes),
        fn() { stored_images.copy_payload(ledger, source, plan.profile) },
        width,
        height,
        bytes,
      )
      |> result.try(types.with_fps(_, types.clip_fps(image)))
      |> result.replace_error(Nil)
  }
}

/// unlinked. a cancelled or timed out request does not stop the encode.
fn make(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
) -> Nil {
  let worker =
    process.spawn_unlinked(fn() {
      let _copied =
        lock.hold(Copying(source, plan.profile), lock.Forever, fn() {
          copy_under_lock(ledger, image, source, plan)
        })
      Nil
    })
  let monitor = process.monitor(worker)
  let timeout = case plan.encoding {
    FitPicture(_) -> renderer.timeout_ms
    EncodeClip(..) -> transcode.timeout_ms
  }
  let _waited =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2 * timeout + 10_000)
  process.demonitor_process(monitor)
}

fn copy_under_lock(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
) -> Result(Nil, String) {
  case stored_images.copy(ledger, source, plan.profile) {
    Ok(None) ->
      lock.hold(encoder_slot(source, plan.profile), lock.Forever, fn() {
        // unreadable payloads are not saved. a later request tries again.
        case payload(image) {
          Ok(bytes) -> save(ledger, image, source, plan, bytes)
          Error(Nil) -> Ok(Nil)
        }
      })
      |> result.replace_error("no encoder slot was granted")
      |> result.flatten
    _ -> Ok(Nil)
  }
}

fn save(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
  bytes: BitArray,
) -> Result(Nil, String) {
  let made = case plan.encoding {
    FitPicture(edge) -> fit_picture(bytes, edge)
    EncodeClip(mime_type, encode) ->
      encode(bytes)
      |> result.try(fn(copy) {
        meaningful(copy, image)
        |> result.try(readable_clip(_, mime_type))
        |> result.map_error(transcode.Failed)
      })
  }
  let retry_at = case made {
    Error(transcode.Interrupted(_)) -> Some(albedo_clock.system_ms() + retry_ms)
    _ -> None
  }
  made
  |> result.map_error(fn(failure) { failure.reason })
  |> stored_images.save_copy(ledger, source, plan.profile, _, retry_at)
}

fn meaningful(copy: BitArray, image: types.Image) -> Result(BitArray, String) {
  let #(_, _, _, original) = types.image_meta(image)
  case bit_array.byte_size(copy) * 4 <= original * 3 {
    True -> Ok(copy)
    False -> Error("the copy saves less than a quarter")
  }
}

fn fit_picture(
  bytes: BitArray,
  edge: Int,
) -> Result(stored_images.Derived, transcode.Failure) {
  use #(mime_type, copy, width, height, size) <- result.try(
    renderer.fit_bytes(bytes, edge) |> result.map_error(transcode.Interrupted),
  )
  case width <= edge && height <= edge {
    False -> Error(transcode.Failed("the fitted picture exceeds its bounds"))
    True ->
      pictures.validate(
        mime_type,
        bit_array.base64_encode(copy, True),
        width,
        height,
        size,
      )
      |> result.replace(stored_images.Derived(mime_type, copy, width, height))
      |> result.map_error(transcode.Failed)
  }
}

fn readable_clip(
  copy: BitArray,
  mime_type: String,
) -> Result(stored_images.Derived, String) {
  let read =
    albedo_image.inspect_media(
      bit_array.base64_encode(copy, True),
      types.max_clip_bytes,
    )
  case read {
    Ok(albedo_image.Image(mime_type: read, ..)) if read == mime_type ->
      Ok(stored_images.Derived(mime_type, copy, 0, 0))
    Ok(albedo_image.Image(mime_type: read, ..)) ->
      Error("ffmpeg wrote " <> read <> ", not " <> mime_type)
    Error(Nil) -> Error("ffmpeg wrote a clip albedo cannot read")
  }
}

fn base64_size(bytes: Int) -> Int {
  4 * { { bytes + 2 } / 3 }
}

fn payload(image: types.Image) -> Result(BitArray, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> Ok(data)
    types.StoredData(read:, ..) -> read()
    types.HeldData(_) -> Error(Nil)
  }
  |> result.try(bit_array.base64_decode)
}

fn encoder_slot(source: String, profile: String) -> Encoder {
  Encoder(phash2(#(source, profile), encoders))
}

@external(erlang, "erlang", "phash2")
fn phash2(term: a, range: Int) -> Int
