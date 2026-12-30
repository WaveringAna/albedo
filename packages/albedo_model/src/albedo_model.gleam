//// The provider-neutral model types: a request and its inputs, tools and
//// options, the stream events and finished turn a provider answers with,
//// replay items carried between turns, images, usage, and typed errors and
//// refusals. Each protocol package encodes and decodes its own wire to and
//// from these.
////
//// Sessions persist some of these constructors as external terms, so keep
//// their names, field order and arity (robot-docs/migrations.md, "Persisted
//// terms").

import albedo_http/body as request_body
import albedo_json
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/pair
import gleam/result
import gleam/string

/// Loads this module, whose code names the constructors persisted images,
/// replay items and inputs hold: loading it creates their atoms, which a safe
/// `binary_to_term` of a persisted term needs (robot-docs/migrations.md,
/// "Persisted terms"). A decoder calls it before decoding, so a rename breaks
/// the build instead of the decode.
pub fn preload() -> Nil {
  Nil
}

pub type Protocol {
  Responses
  ChatCompletions
}

/// The protocol's saved-name form, as profiles and carried proxy state spell it.
pub fn protocol_name(protocol: Protocol) -> String {
  case protocol {
    Responses -> "responses"
    ChatCompletions -> "chat_completions"
  }
}

pub fn protocol_decoder() -> decode.Decoder(Protocol) {
  decode.string
  |> decode.then(fn(name) {
    case name {
      "responses" -> decode.success(Responses)
      "chat_completions" -> decode.success(ChatCompletions)
      _ -> decode.failure(Responses, "protocol")
    }
  })
}

pub const max_image_bytes = 5_242_880

pub const max_image_encoded_bytes = 6_990_508

/// albedo's ceiling on one clip, whatever its wire takes: it crosses the
/// kernel link, sits in json as base64 and goes with every request. 20 MiB
/// holds minutes of compressed audio or a short video.
pub const max_clip_bytes = 20_971_520

pub const max_clip_encoded_bytes = 27_962_028

/// albedo's ceiling on the base64 clips one request carries, however much
/// its wire takes: every turn sends the whole history's clips again.
/// antigravity took a 100 MB request.
pub const request_clip_budget = 67_108_864

pub const max_image_edge = 16_384

const max_image_pixels = 40_000_000

/// The images a provider accepts. `max_edge` must hold for every image of
/// every request the session will send, so it is the strictest bound the
/// provider applies as a conversation grows, not the one for a lone image.
/// `max_images` is how many one request may carry, when the provider says.
/// `vision` is what a renderer needs to size images for the provider.
/// `media` is the clip types the wire carries, and `frame_rate` whether it
/// can ask the model to sample a video at a rate. `clip_budget` is the base64
/// bytes of clips one request may carry, leaving the rest of the provider's
/// request limit to text and pictures, and `max_clip_bytes` the most one clip
/// may hold decoded; `runtime.upstream` holds both to albedo's ceilings. A wire
/// without clips leaves them at the ceilings. `fidelity` is what the model
/// takes in of a clip: a wire leaves it `full_fidelity`, and
/// `runtime.upstream` fills it from the model facts.
pub type ImageLimits {
  ImageLimits(
    max_edge: Int,
    max_images: Option(Int),
    vision: VisionProfile,
    media: List(String),
    frame_rate: Bool,
    clip_budget: Int,
    max_clip_bytes: Int,
    fidelity: Fidelity,
  )
}

/// A route can narrow the picture budget but cannot relax a provider limit.
/// An absent count leaves the other limit in force. Clips have their own budget.
pub fn limit_pictures(limits: ImageLimits, count: Option(Int)) -> ImageLimits {
  let max_images = case limits.max_images, count {
    Some(wire), Some(requested) -> Some(int.min(wire, requested))
    None, count | count, None -> count
  }
  ImageLimits(..limits, max_images:)
}

pub fn takes_pictures(limits: ImageLimits) -> Bool {
  limits.max_images != Some(0)
}

/// clips are resent with each request. ones past these bounds go as copies.
pub type Fidelity {
  Fidelity(
    audio: Option(AudioCopy),
    video: Option(VideoCopy),
    max_fps: Option(Float),
    tokens: Option(ClipTokens),
  )
}

pub type ClipTokens {
  ClipTokens(audio: Int, frame: Int)
}

pub type AudioCopy {
  AudioCopy(sources: List(String), rate: Int, kbps: Int)
}

pub type VideoCopy {
  VideoCopy(edge: Int, fps: Float, audio: AudioCopy)
}

/// a model the model facts do not describe is sent its clips whole.
pub const full_fidelity = Fidelity(None, None, None, None)

/// How a provider reads and carries images, beyond what it refuses:
/// `geometry` is the vision stack whose glyph legibility frames are sized for,
/// `uploaded` is whether images reach it through a files API rather than inline
/// in the request, and `frame_cap` is how many frames a request may carry when
/// `max_images` states no count.
pub type VisionProfile {
  VisionProfile(geometry: VisionGeometry, uploaded: Bool, frame_cap: Int)
}

pub type VisionGeometry {
  AnthropicGeometry
  OpenaiGeometry
  GeminiGeometry
  /// A provider that does not say which stack answers.
  DefaultGeometry
}

/// oh-my-pi's floor for a provider nobody measured; the strictest seen is 5.
pub const default_vision = VisionProfile(DefaultGeometry, False, 5)

pub const anthropic_vision = VisionProfile(AnthropicGeometry, False, 90)

pub const openai_vision = VisionProfile(OpenaiGeometry, False, 200)

pub const gemini_vision = VisionProfile(GeminiGeometry, False, 200)

/// The bounds albedo itself validates images against, for a provider that
/// states none of its own.
pub const any_images =
  ImageLimits(
    max_image_edge,
    None,
    default_vision,
    [],
    False,
    request_clip_budget,
    max_clip_bytes,
    full_fidelity,
  )

/// Anthropic takes an 8000px image alone, but once a request carries more
/// than 20 images every one of them, old turns and tool results included,
/// must fit in 2000px. A working session passes 20 quickly, so that is the
/// bound an image is held to from the start. A request carries at most 600.
/// The models with a 200k window take 100, which the model facts state.
/// It is Anthropic's rule, so it follows the model family to every route.
pub const anthropic_images =
  ImageLimits(
    max_edge: 2000,
    max_images: Some(600),
    vision: anthropic_vision,
    media: [],
    frame_rate: False,
    clip_budget: request_clip_budget,
    max_clip_bytes: max_clip_bytes,
    fidelity: full_fidelity,
  )

/// has to match what `albedo_image/clip` reads from its containers.
const clip_types = [
  "audio/wav", "audio/mpeg", "audio/aac", "audio/flac", "audio/ogg", "audio/mp4",
  "video/mp4", "video/webm",
]

pub const gemini_clips = clip_types

pub const chat_audio = ["audio/wav", "audio/mpeg"]

/// what a Responses `input_audio` data url takes; the ChatGPT backend refused
/// flac and aac in december 2026.
pub const responses_audio = ["audio/wav", "audio/mpeg", "audio/ogg", "audio/mp4"]

pub type MediaKind {
  Picture
  Audio
  Video
}

pub fn media_kind(image: Image) -> MediaKind {
  case image.mime_type {
    "audio/" <> _ -> Audio
    "video/" <> _ -> Video
    _ -> Picture
  }
}

pub fn attached_label(images: List(Image)) -> String {
  use <- bool.guard(
    when: list.all(images, fn(image) { media_kind(image) == Picture }),
    return: "Tool result image:",
  )
  "Tool result media:"
}

pub fn media_refusal(limits: ImageLimits, image: Image) -> Option(String) {
  let readable = list.contains(limits.media, image.mime_type)
  case media_kind(image), clip_fps(image), limits.fidelity.max_fps {
    Picture, _, _ -> None
    _, _, _ if !readable -> Some("this model does not read " <> image.mime_type)
    _, _, _ if image.bytes > limits.max_clip_bytes ->
      Some(
        "this model takes clips of at most "
        <> mebibytes(limits.max_clip_bytes)
        <> ", not "
        <> mebibytes(image.bytes),
      )
    _, None, _ -> None
    _, Some(_), None -> Some("this model takes no fps for a video")
    _, Some(fps), Some(most) if fps >. most ->
      Some(
        "this model samples a video at "
        <> decimal(most)
        <> " fps at most, not "
        <> decimal(fps),
      )
    _, Some(_), Some(_) -> None
  }
}

pub fn decimal(value: Float) -> String {
  let whole = float.truncate(value)
  case int.to_float(whole) == value {
    True -> int.to_string(whole)
    False -> float.to_string(value)
  }
}

/// the request gets the notes, the transcript keeps the images.
pub fn readable_input(limits: ImageLimits, input: Input) -> Input {
  case input {
    UserImage(text, images) ->
      case readable_images(limits, images) {
        #(_, "") -> input
        #([], note) -> User(text <> note)
        #(kept, note) -> UserImage(text <> note, kept)
      }
    ToolOutput(id, output, images) ->
      case readable_images(limits, images) {
        #(_, "") -> input
        #(kept, note) -> ToolOutput(id, output <> note, kept)
      }
    _ -> input
  }
}

fn readable_images(
  limits: ImageLimits,
  images: List(Image),
) -> #(List(Image), String) {
  let #(kept, note) = unreadable(limits, images)
  let #(notes, kept) =
    list.map_fold(kept, [], fn(notes, image) {
      case sampled(limits.fidelity.max_fps, image) {
        #(image, "") -> #(notes, image)
        #(image, note) -> #([note, ..notes], image)
      }
    })
  #(kept, note <> string.concat(list.reverse(notes)))
}

fn sampled(most: Option(Float), image: Image) -> #(Image, String) {
  case clip_fps(image), most {
    Some(fps), Some(most) if fps >. most -> #(
      result.unwrap(with_fps(image, Some(most)), image),
      "\n[1 video sent at "
        <> decimal(most)
        <> " fps, this model's most; asked for "
        <> decimal(fps)
        <> "]",
    )
    Some(fps), None -> #(
      result.unwrap(with_fps(image, None), image),
      "\n[1 video sent without its "
        <> decimal(fps)
        <> " fps: this model samples at its own rate]",
    )
    _, _ -> #(image, "")
  }
}

/// clips are refused on arrival. this trims only a history already over the
/// budget, after a switch to a smaller one, to larger copies or originals, or
/// with ffmpeg gone. a clip past the per-clip cap goes too. pictures past
/// `max_images` go oldest first, a batch at a time. only the request loses them.
pub fn within_request_budget(
  inputs: List(Input),
  limits: ImageLimits,
) -> List(Input) {
  let held = list.fold(inputs, 0, fn(held, input) { held + pictures_in(input) })
  let limits =
    ImageLimits(
      ..limits,
      max_images: option.map(limits.max_images, pictures_kept(held, _)),
    )
  inputs
  |> list.reverse
  |> trim_media(Spent(0, 0), fn(spent, images) {
    budgeted(limits, spent, images)
  })
  |> list.reverse
}

/// Drop the oldest pictures from the request until their base64 covers
/// the excess bytes. Leave room for an omission note in each affected input.
pub fn without_oldest_pictures(
  inputs: List(Input),
  excess: Int,
) -> List(Input) {
  let omission = omitted(
    _,
    "image(s)",
    "request size limit. await commands.shake() lists pictures by transcript row",
  )
  let cost = string.code_unit_size(omission(1))
  trim_media(inputs, excess, fn(remaining, images) {
    let #(remaining, kept, lost) =
      list.fold(images, #(remaining, [], 0), fn(state, image) {
        let #(remaining, kept, lost) = state
        case media_kind(image), lost {
          Picture, 0 if remaining > 0 -> #(
            remaining + cost - image_size(image),
            kept,
            1,
          )
          Picture, _ if remaining > 0 -> #(
            remaining - image_size(image),
            kept,
            lost + 1,
          )
          _, _ -> #(remaining, [image, ..kept], lost)
        }
      })
    #(remaining, list.reverse(kept), omission(lost))
  })
}

fn trim_media(
  inputs: List(Input),
  initial: a,
  trim: fn(a, List(Image)) -> #(a, List(Image), String),
) -> List(Input) {
  inputs
  |> list.map_fold(initial, fn(spent, input) {
    case input {
      UserImage(text, images) ->
        case trim(spent, images) {
          #(spent, _, "") -> #(spent, input)
          #(spent, [], note) -> #(spent, User(text <> note))
          #(spent, kept, note) -> #(spent, UserImage(text <> note, kept))
        }
      ToolOutput(id, output, images) ->
        case trim(spent, images) {
          #(spent, _, "") -> #(spent, input)
          #(spent, kept, note) -> #(spent, ToolOutput(id, output <> note, kept))
        }
      _ -> #(spent, input)
    }
  })
  |> pair.second
}

fn input_media(input: Input) -> List(Image) {
  case input {
    UserImage(_, images) | ToolOutput(_, _, images) -> images
    _ -> []
  }
}

fn pictures_in(input: Input) -> Int {
  list.count(input_media(input), fn(image) { media_kind(image) == Picture })
}

/// Clips are audio and video inputs. Counting them separately would upload
/// their bytes twice.
pub fn carries_clip(input: Input) -> Bool {
  list.any(input_media(input), fn(image) { media_kind(image) != Picture })
}

/// dropping one picture for each new one would break the cached prefix on every
/// request. whole batches, counted from the first picture, leave the oldest one
/// sent where it is until the next batch goes.
fn pictures_kept(held: Int, most: Int) -> Int {
  let batch = int.max(1, most / 10)
  let over = int.max(0, held - most)
  held - { over + batch - 1 } / batch * batch
}

type Spent {
  Spent(clip_bytes: Int, pictures: Int)
}

type Trim {
  Trim(spent: Spent, kept: List(Image), large: Int, clips: Int, pictures: Int)
}

fn budgeted(
  limits: ImageLimits,
  spent: Spent,
  images: List(Image),
) -> #(Spent, List(Image), String) {
  let trim =
    list.fold(list.reverse(images), Trim(spent, [], 0, 0, 0), fn(trim, image) {
      let Trim(spent:, kept:, ..) = trim
      let size = image_size(image)
      case media_kind(image) {
        Picture ->
          case limits.max_images {
            Some(most) if spent.pictures >= most ->
              Trim(..trim, pictures: trim.pictures + 1)
            _ ->
              Trim(
                ..trim,
                spent: Spent(..spent, pictures: spent.pictures + 1),
                kept: [image, ..kept],
              )
          }
        _ if image.bytes > limits.max_clip_bytes ->
          Trim(..trim, large: trim.large + 1)
        _ if spent.clip_bytes + size <= limits.clip_budget ->
          Trim(
            ..trim,
            spent: Spent(..spent, clip_bytes: spent.clip_bytes + size),
            kept: [image, ..kept],
          )
        _ -> Trim(..trim, clips: trim.clips + 1)
      }
    })
  let note =
    omitted(
      trim.large,
      "clip(s)",
      "this model takes clips of at most " <> mebibytes(limits.max_clip_bytes),
    )
    <> omitted(
      trim.clips,
      "clip(s)",
      "newer clips fill this request's media budget",
    )
    <> omitted(
      trim.pictures,
      "image(s)",
      "newer images fill this request's image limit",
    )
  #(trim.spent, trim.kept, note)
}

fn omitted(count: Int, what: String, why: String) -> String {
  case count {
    0 -> ""
    _ ->
      "\n[" <> int.to_string(count) <> " " <> what <> " omitted: " <> why <> "]"
  }
}

pub fn clip_budget_refusal(
  budget: Int,
  held: Int,
  adding: Int,
) -> Option(String) {
  use <- bool.guard(when: adding <= 0 || held + adding <= budget, return: None)
  Some(
    "these clips take "
    <> mebibytes(adding)
    <> ", and the session's clips already hold "
    <> mebibytes(held)
    <> " of the "
    <> mebibytes(budget)
    <> " one request carries",
  )
}

pub fn mebibytes(bytes: Int) -> String {
  decimal(float.to_precision(int.to_float(bytes) /. 1_048_576.0, 1)) <> " MiB"
}

fn unreadable(
  limits: ImageLimits,
  images: List(Image),
) -> #(List(Image), String) {
  let #(kept, dropped) =
    list.partition(images, fn(image) {
      case media_kind(image) {
        Picture -> takes_pictures(limits)
        _ -> list.contains(limits.media, image.mime_type)
      }
    })
  let #(pictures, clips) =
    list.partition(dropped, fn(image) { media_kind(image) == Picture })
  let pictures_note = case pictures {
    [] -> ""
    _ ->
      "\n["
      <> int.to_string(list.length(pictures))
      <> " image(s) omitted: this model reads text only]"
  }
  let clips_note = case clips {
    [] -> ""
    _ ->
      "\n["
      <> int.to_string(list.length(clips))
      <> " clip(s) omitted: this model does not read "
      <> string.join(
        list.unique(list.map(clips, fn(clip) { clip.mime_type })),
        ", ",
      )
      <> "]"
  }
  #(kept, pictures_note <> clips_note)
}

/// width and height are display metadata, not proof the bytes decode.
pub opaque type Image {
  Image(mime_type: String, data: ImageData, width: Int, height: Int, bytes: Int)
  /// pictures and plain clips stay `Image`, since saved sessions store that.
  Clip(
    mime_type: String,
    data: ImageData,
    width: Int,
    height: Int,
    bytes: Int,
    options: ClipOptions,
  )
}

pub type ClipOptions {
  ClipOptions(fps: Float)
}

pub fn clip_tokens(
  fidelity: Fidelity,
  clip: Image,
  duration_ms: Int,
) -> Option(Int) {
  use tokens <- option.then(fidelity.tokens)
  let sound = duration_ms * tokens.audio / 1000
  case media_kind(clip) {
    Picture -> None
    Audio -> Some(sound)
    Video -> {
      let fps =
        option.or(
          clip_fps(clip),
          option.map(fidelity.video, fn(video) { video.fps }),
        )
        |> option.unwrap(1.0)
      let frames = float.ceiling(int.to_float(duration_ms) *. fps /. 1000.0)
      Some(sound + float.round(frames) * tokens.frame)
    }
  }
}

pub fn clip_fps(image: Image) -> Option(Float) {
  case image {
    Clip(options: ClipOptions(fps), ..) -> Some(fps)
    Image(..) -> None
  }
}

/// whether a model takes the rate is checked by media_refusal, not here.
pub fn with_fps(image: Image, fps: Option(Float)) -> Result(Image, Error) {
  let plain =
    Image(image.mime_type, image.data, image.width, image.height, image.bytes)
  case fps, media_kind(image) {
    None, _ -> Ok(plain)
    Some(fps), Video if fps >. 0.0 ->
      Ok(Clip(
        image.mime_type,
        image.data,
        image.width,
        image.height,
        image.bytes,
        ClipOptions(fps),
      ))
    Some(_), Video -> Error(InvalidRequest("fps must be above 0"))
    Some(_), _ -> Error(InvalidRequest("only a video takes fps"))
  }
}

/// Where an image's base64 payload lives. A saved image is a content hash into
/// the daemon's image table (see `sdk/image_codec`): its bytes are read only
/// while a request body is being written, so a loaded transcript holds
/// references rather than every screenshot it ever showed the model.
pub type ImageData {
  InlineData(data: String)
  /// `size` is the payload's byte length; `read` returns exactly those bytes.
  StoredData(hash: String, size: Int, read: fn() -> Result(String, Nil))
  /// A picture the provider already holds as the uploaded file `file`, sent
  /// by reference. Albedo has no bytes for it, so only a wire that names
  /// uploaded files (`extension.Upstream.files`) can carry it.
  HeldData(file: String)
}

pub fn image(
  mime_type: String,
  data: String,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Image, Error) {
  use _ <- result.try(image_error(
    mime_type,
    string.code_unit_size(data) > 0
      && string.code_unit_size(data) <= max_encoded_bytes(mime_type),
    width,
    height,
    bytes,
  ))
  Ok(Image(mime_type, InlineData(data), width, height, bytes))
}

pub fn max_bytes(mime_type: String) -> Int {
  use <- bool.guard(
    when: list.contains(clip_types, mime_type),
    return: max_clip_bytes,
  )
  max_image_bytes
}

pub fn max_encoded_bytes(mime_type: String) -> Int {
  use <- bool.guard(
    when: list.contains(clip_types, mime_type),
    return: max_clip_encoded_bytes,
  )
  max_image_encoded_bytes
}

/// The validity contract of `image` and `stored_image`: an allowed MIME type,
/// a nonempty bounded payload, bounded dimensions, and a bounded byte count.
fn image_error(
  mime_type: String,
  payload: Bool,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Nil, Error) {
  let clip = list.contains(clip_types, mime_type)
  use <- bool.guard(
    when: !is_supported_media_type(mime_type, clip),
    return: Error(InvalidRequest(
      "image must be PNG, JPEG, or WebP, or a clip of a type albedo carries",
    )),
  )
  use <- bool.guard(
    when: !payload,
    return: Error(InvalidRequest("invalid image payload size")),
  )
  use <- bool.guard(
    when: !valid_dimensions(clip, width, height),
    return: Error(InvalidRequest("invalid image dimensions")),
  )
  use <- bool.guard(
    when: bytes <= 0 || bytes > max_bytes(mime_type),
    return: Error(InvalidRequest("invalid decoded image size")),
  )
  Ok(Nil)
}

fn is_supported_media_type(mime_type: String, clip: Bool) -> Bool {
  mime_type == "image/png"
  || mime_type == "image/jpeg"
  || mime_type == "image/webp"
  || clip
}

fn valid_dimensions(clip: Bool, width: Int, height: Int) -> Bool {
  case clip {
    True -> width == 0 && height == 0
    False ->
      width > 0
      && height > 0
      && width <= max_image_edge
      && height <= max_image_edge
      && width * height <= max_image_pixels
  }
}

/// A stored image assembled directly, as compaction frames and loaded
/// transcripts need: same validity contract as `image`, payload read lazily.
pub fn stored_image(
  mime_type: String,
  hash: String,
  size: Int,
  read: fn() -> Result(String, Nil),
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Image, Error) {
  use _ <- result.try(image_error(
    mime_type,
    size > 0 && size <= max_encoded_bytes(mime_type),
    width,
    height,
    bytes,
  ))
  Ok(Image(mime_type, StoredData(hash, size, read), width, height, bytes))
}

/// A picture the provider holds as the uploaded file `file`, with the
/// MIME type, dimensions and decoded size its upload had: the validity
/// contract of `image` without a payload.
pub fn held_image(
  mime_type: String,
  file: String,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Image, Error) {
  use _ <- result.try(image_error(
    mime_type,
    file != "" && !list.contains(clip_types, mime_type),
    width,
    height,
    bytes,
  ))
  Ok(Image(mime_type, HeldData(file), width, height, bytes))
}

/// The SHA-256 of an image's base64 payload, the key the image store files
/// it under, so two copies of one picture have the same identity. A held
/// picture's identity is its file id.
pub fn image_identity(image: Image) -> String {
  case image.data {
    InlineData(data) ->
      crypto.hash(crypto.Sha256, bit_array.from_string(data))
      |> bit_array.base16_encode
      |> string.lowercase
    StoredData(hash, _, _) -> hash
    HeldData(file) -> file
  }
}

/// MIME type, width, height, and decoded byte count.
pub fn image_meta(image: Image) -> #(String, Int, Int, Int) {
  #(image.mime_type, image.width, image.height, image.bytes)
}

pub fn image_data(image: Image) -> ImageData {
  image.data
}

/// The base64 payload's byte length, known without reading a stored payload.
/// A held picture carries none.
pub fn image_size(image: Image) -> Int {
  case image.data {
    InlineData(data) -> string.code_unit_size(data)
    StoredData(size: size, ..) -> size
    HeldData(_) -> 0
  }
}

pub type Input {
  User(String)
  /// User text and the images attached to it, in attachment order.
  UserImage(String, List(Image))
  Assistant(String)
  ToolOutput(call_id: String, output: String, images: List(Image))
  Replay(ReplayItem)
}

pub type Tool {
  Tool(name: String, description: String, parameters: Json, strict: Bool)
}

pub type Request {
  Request(
    model: String,
    instructions: Option(String),
    input: List(Input),
    tools: List(Tool),
    max_output_tokens: Option(Int),
    options: Options,
  )
}

/// The output limit a wire that requires one sends: the request's own, which
/// `runtime.upstream` fills in, so only a request that bypassed it has none.
pub fn required_output_limit(
  request: Request,
  wire: String,
) -> Result(Int, Error) {
  case request.max_output_tokens {
    Some(tokens) if tokens > 0 -> Ok(tokens)
    Some(_) -> Error(InvalidRequest("max_output_tokens must be positive"))
    None ->
      Error(InvalidRequest(
        request.model <> ": " <> wire <> " requires max_output_tokens",
      ))
  }
}

pub type Purpose {
  GeneralRequest
  SessionTitle
}

/// A reasoning effort a request asks for, lowest first. A provider sends the
/// level its model takes: this one when the model offers it, otherwise the
/// one its own rule picks.
pub type Effort {
  /// No reasoning, for a model that can turn it off.
  NoReasoning
  Minimal
  Low
  Medium
  High
  XHigh
  Max
}

/// The name sessions, profiles, and the API spell `effort` with.
pub fn effort_name(effort: Effort) -> String {
  case effort {
    NoReasoning -> "none"
    Minimal -> "minimal"
    Low -> "low"
    Medium -> "medium"
    High -> "high"
    XHigh -> "xhigh"
    Max -> "max"
  }
}

/// The effort `name` spells, as `effort_name` writes it.
pub fn parse_effort(name: String) -> Result(Effort, Nil) {
  case name {
    "none" -> Ok(NoReasoning)
    "minimal" -> Ok(Minimal)
    "low" -> Ok(Low)
    "medium" -> Ok(Medium)
    "high" -> Ok(High)
    "xhigh" -> Ok(XHigh)
    "max" -> Ok(Max)
    _ -> Error(Nil)
  }
}

/// The efforts `names` spell, lowest first, leaving out a name that is none.
pub fn parse_efforts(names: List(String)) -> List(Effort) {
  list.filter_map(names, parse_effort)
  |> list.unique
  |> list.sort(compare_effort)
}

/// Orders efforts lowest first.
fn compare_effort(a: Effort, b: Effort) -> order.Order {
  int.compare(effort_rank(a), effort_rank(b))
}

/// `wanted` when `offered` holds it, else the highest offered level below it,
/// else the lowest above it; `None` when nothing is offered. Stepping down
/// never turns reasoning off.
pub fn nearest_effort(wanted: Effort, offered: List(Effort)) -> Option(Effort) {
  let rank = effort_rank(wanted)
  let below =
    list.filter(offered, fn(level) {
      level == wanted || effort_rank(level) < rank && level != NoReasoning
    })
  let above = list.filter(offered, fn(level) { effort_rank(level) > rank })
  list.max(below, compare_effort)
  |> result.lazy_or(fn() { list.max(above, fn(a, b) { compare_effort(b, a) }) })
  |> option.from_result
}

/// `request` asking for the level in `offered` nearest the one it asks for,
/// by `nearest_effort`, and for none when `offered` is empty: the rule a
/// provider applies with the levels its catalog lists for the model.
pub fn within_efforts(request: Request, offered: List(Effort)) -> Request {
  let effort = option.then(request.options.effort, nearest_effort(_, offered))
  Request(..request, options: Options(..request.options, effort: effort))
}

fn effort_rank(effort: Effort) -> Int {
  case effort {
    NoReasoning -> 0
    Minimal -> 1
    Low -> 2
    Medium -> 3
    High -> 4
    XHigh -> 5
    Max -> 6
  }
}

/// Request controls; `None` and `[]` keep the provider's default.
/// A provider applies the ones its wire can express.
pub type Options {
  Options(
    temperature: Option(Float),
    top_p: Option(Float),
    stop: List(String),
    tool_choice: Option(ToolChoice),
    parallel_tool_calls: Option(Bool),
    /// The reasoning effort to ask for; `None` leaves it to the provider.
    effort: Option(Effort),
    /// Explicit provider processing tier; absent keeps its normal default.
    service_tier: Option(String),
    /// Explicit Codex-only cyber program. Never interpreted as a model ID.
    cyber_access: Option(String),
    format: Option(Format),
    /// Whether the request asks the provider to write a prompt cache. A
    /// one-off request, such as a summary nobody sends again, should not
    /// pay for a write; providers that cache implicitly ignore it.
    cache: Bool,
    /// Whether a rate-limited request may wait for room or move to another
    /// account. One racing a cache's expiry gives up at its first limit.
    patient: Bool,
    /// The most output, thinking included, the model's window leaves after
    /// this request's prompt, when the catalogue knows the window. A wire that
    /// adds a thinking budget on top of `max_output_tokens` keeps the sum
    /// within it.
    output_room: Option(Int),
    /// How many leading bytes of `instructions` every session shares: the base
    /// prompt and tool docs, before the workspace's context. A wire that marks
    /// cache prefixes ends one there, so a new session reads them from cache;
    /// 0 marks none.
    shared_instructions: Int,
    purpose: Purpose,
    /// Conversation state to keep on the provider, for a wire that keeps any
    /// (Anthropic's message threads). `None` sends the whole input as always.
    thread: Option(Thread),
  )
}

/// What a request asks of the provider's copy of its conversation. The caller
/// keeps its own copy and always sends the whole input: a wire that cannot
/// continue sends all of it instead.
pub type Thread {
  /// Keep this conversation, with the reply, so a later request can continue
  /// it. `Turn.thread` names the reply to continue from.
  StartThread
  /// The provider's thread already holds everything up to and including its
  /// reply `previous`, the input's last assistant turn: send only what
  /// follows it. A thread the provider no longer has starts a new one.
  ContinueThread(previous: String)
}

pub const defaults =
  Options(
    None,
    None,
    [],
    None,
    None,
    None,
    None,
    None,
    None,
    True,
    True,
    None,
    0,
    GeneralRequest,
    None,
  )

/// A title is a one-off call. It uses the lowest effort the model supports
/// and gives up on the first rate limit.
pub fn title_options(options: Options) -> Options {
  Options(
    ..options,
    effort: Some(NoReasoning),
    cache: False,
    patient: False,
    purpose: SessionTitle,
  )
}

/// Keep tool definitions for replay, but ask for text without a cache write.
pub fn one_off_text(options: Options) -> Options {
  Options(..options, tool_choice: Some(NoTool), cache: False)
}

/// Reuse the output budget recorded for this prompt. A missing limit leaves
/// the request's own limit in force.
pub fn restore_output(
  request: Request,
  limit: Option(Int),
  room: Option(Int),
) -> Request {
  Request(
    ..request,
    max_output_tokens: option.or(limit, request.max_output_tokens),
    options: Options(..request.options, output_room: room),
  )
}

/// A background call races the prefix's cache expiry, so it never waits for
/// a rate limit. A longer prompt needs a new estimate of the room left.
pub fn background_request(
  request: Request,
  max_output_tokens: Int,
  extra: Option(Input),
) -> Request {
  let #(input, room) = case extra {
    None -> #(request.input, request.options.output_room)
    Some(item) -> #(list.append(request.input, [item]), None)
  }
  Request(
    ..request,
    input:,
    max_output_tokens: Some(max_output_tokens),
    options: Options(..request.options, patient: False, output_room: room),
  )
}

/// Resolve the tier for the model on each enabled attempt. Disabled attempts
/// clear any tier from an earlier request without consulting the provider.
pub fn for_fast_mode(
  request: Request,
  enabled: Bool,
  resolve: fn(String) -> Result(String, Error),
) -> Result(Request, Error) {
  let tier = case enabled {
    True -> result.map(resolve(request.model), Some)
    False -> Ok(None)
  }
  use service_tier <- result.map(tier)
  Request(..request, options: Options(..request.options, service_tier:))
}

/// A stored conversation starts a new thread unless the caller finds a
/// matching reply to continue. Without storage, send no thread at all.
pub fn for_conversation(
  request: Request,
  store: Bool,
  previous: fn() -> Option(String),
) -> Request {
  let thread = case store {
    False -> None
    True ->
      case previous() {
        None -> Some(StartThread)
        Some(reply) -> Some(ContinueThread(reply))
      }
  }
  Request(..request, options: Options(..request.options, thread:))
}

/// `request`'s instructions cut after the start every session shares
/// (`shared_instructions`), when there is something on both sides.
pub fn split_instructions(request: Request) -> Option(#(String, String)) {
  let shared = request.options.shared_instructions
  use <- bool.guard(shared <= 0, None)
  use text <- option.then(request.instructions)
  let bytes = bit_array.from_string(text)
  let rest = bit_array.byte_size(bytes) - shared
  case bit_array.slice(bytes, 0, shared), bit_array.slice(bytes, shared, rest) {
    Ok(head), Ok(tail) if rest > 0 ->
      case bit_array.to_string(head), bit_array.to_string(tail) {
        Ok(head), Ok(tail) -> Some(#(head, tail))
        _, _ -> None
      }
    _, _ -> None
  }
}

pub type ToolChoice {
  AnyTool
  NoTool
  AutoTool
  NamedTool(String)
}

/// Structured output: any JSON object, or one matching `schema`.
pub type Format {
  JsonObject
  JsonSchema(name: String, schema: Json, strict: Bool)
}

/// An unmodified provider output object, including opaque replay fields, and
/// its JSON, encoded once: every request and size estimate reuses it.
pub opaque type ReplayItem {
  ReplayItem(protocol: Protocol, value: Dynamic, json: String)
}

pub fn replay_protocol(item: ReplayItem) -> Protocol {
  item.protocol
}

pub fn replay_decoder(protocol: Protocol) -> decode.Decoder(ReplayItem) {
  use value <- decode.then(decode.dynamic)
  use _ <- decode.then(replay_shape(protocol))
  decode.success(replay_item(protocol, value))
}

/// Build replay from locally encoded JSON. The item spells its JSON as a
/// reload from the transcript does, whatever order `value` names its fields.
pub fn replay_from_json(
  protocol: Protocol,
  value: Json,
) -> Result(ReplayItem, json.DecodeError) {
  json.to_string(value) |> json.parse(replay_decoder(protocol))
}

fn replay_shape(protocol: Protocol) -> decode.Decoder(Nil) {
  case protocol {
    Responses -> {
      use _ <- decode.field("type", decode.string)
      decode.success(Nil)
    }
    ChatCompletions -> {
      use role <- decode.field("role", decode.string)
      case role {
        "assistant" -> decode.success(Nil)
        _ -> decode.failure(Nil, "assistant message")
      }
    }
  }
}

/// A replay item for `value`, which it re-reads from its own JSON so that
/// unescaped strings share those bytes instead of holding a second copy:
/// OTP's `json:decode` returns unescaped strings as sub-binaries of its input.
pub fn replay_item(protocol: Protocol, value: Dynamic) -> ReplayItem {
  let json = albedo_json.encode(value)
  ReplayItem(protocol, json_decode(json), json)
}

/// The item's decoded object.
pub fn replay_value(item: ReplayItem) -> Dynamic {
  item.value
}

@external(erlang, "json", "decode")
fn json_decode(json: String) -> Dynamic

pub fn replay_json(item: ReplayItem) -> Json {
  preencoded(item.json)
}

/// Whether the item's object has `field`.
pub fn replay_has(item: ReplayItem, field: String) -> Bool {
  decode.run(item.value, decode.at([field], decode.dynamic)) |> result.is_ok
}

/// The item's JSON with `field` added first, which the item must lack. The
/// stored JSON is spliced in, not copied.
pub fn replay_json_with(item: ReplayItem, field: String, value: Json) -> Json {
  case item.json {
    "{" <> rest ->
      iodata([
        raw("{"),
        json.string(field),
        raw(":"),
        value,
        raw(","),
        raw(rest),
      ])
    _ -> {
      // nolint: avoid_panic -- ReplayItem constructors guarantee item.json is a JSON object.
      panic as "a replay item's JSON is an object"
    }
  }
}

/// The size of the item's JSON in bytes.
pub fn replay_bytes(item: ReplayItem) -> Int {
  string.code_unit_size(item.json)
}

/// Encoded JSON is already a valid `Json` on Erlang; a binary passes through.
@external(erlang, "erlang", "iolist_to_binary")
fn preencoded(json: String) -> Json

/// Decode a saved provider item with a caller-selected typed view.
pub fn inspect_item(
  item: ReplayItem,
  decoder: decode.Decoder(a),
) -> Result(a, List(decode.DecodeError)) {
  decode.run(item.value, decoder)
}

/// A decoded JSON value re-encoded, unchanged, for the adapters that decode
/// with `decode.dynamic` and must emit exactly what they read.
pub fn encode_value(value: Dynamic) -> Json {
  albedo_json.to_json(value)
}

/// A base64 image payload as a JSON string; a stored payload reads lazily.
/// A held picture has no payload, so the request carrying it fails to send.
pub fn base64_string(data: ImageData) -> Json {
  case data {
    StoredData(size:, read:, ..) ->
      iodata([raw("\""), stored_payload(size, read), raw("\"")])
    InlineData(data) -> json.string(data)
    HeldData(_) -> iodata([raw("\""), unsendable(), raw("\"")])
  }
}

/// A `data:` URL as a JSON string without concatenating the payload first.
/// The base64 alphabet needs no JSON escaping, so clean data is emitted as
/// is. A stored payload is always clean (see `stored_image`) and reads lazily.
pub fn data_url(mime_type: String, data: ImageData) -> Json {
  let prefix = raw("\"data:" <> mime_type <> ";base64,")
  case data {
    StoredData(size:, read:, ..) ->
      iodata([prefix, stored_payload(size, read), raw("\"")])
    InlineData(data) ->
      case base64_clean(bit_array.from_string(data)) {
        True -> iodata([prefix, raw(data), raw("\"")])
        False -> json.string("data:" <> mime_type <> ";base64," <> data)
      }
    HeldData(_) -> iodata([prefix, unsendable(), raw("\"")])
  }
}

fn base64_clean(data: BitArray) -> Bool {
  case data {
    <<>> -> True
    <<byte, rest:bytes>> -> is_base64_byte(byte) && base64_clean(rest)
    _ -> False
  }
}

fn is_base64_byte(byte: Int) -> Bool {
  in_range(byte, 0x41, 0x5A)
  || in_range(byte, 0x61, 0x7A)
  || in_range(byte, 0x30, 0x39)
  || byte == 0x2B
  || byte == 0x2F
  || byte == 0x3D
}

fn in_range(value: Int, low: Int, high: Int) -> Bool {
  value >= low && value <= high
}

/// A stored payload as a deferred body part, which the streaming transport
/// reads only while it writes the request, so at most one image payload is
/// held at a time. Nothing else may serialize a body that holds one.
fn stored_payload(size: Int, read: fn() -> Result(String, Nil)) -> Json {
  coerce(
    request_body.deferred(size, fn() {
      result.map(read(), bit_array.from_string)
    }),
  )
}

/// A deferred part that fails to read, which fails the request as it is
/// written: the payload of a held picture on a wire that cannot name it.
fn unsendable() -> Json {
  coerce(request_body.deferred(1, fn() { Error(Nil) }))
}

// Encoded JSON is iodata on Erlang, so text and JSON pieces join as a list.
fn iodata(parts: List(Json)) -> Json {
  coerce(parts)
}

fn raw(text: String) -> Json {
  coerce(text)
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

pub type ToolCall {
  ToolCall(id: String, name: String, arguments: String)
}

/// Where a request asks its provider to end a cached prefix, and how long
/// that entry should live. Providers that cache on their own get none.
pub type CacheMark {
  CacheMark(through: CacheSpan, ttl_seconds: Int)
}

/// The part of a request a cached prefix runs through, in prefix order.
pub type CacheSpan {
  ToolsSpan
  /// Through the shared start of the system prompt (`shared_instructions`).
  SharedSystemSpan
  SystemSpan
  /// Through the projected input at this index.
  InputSpan(index: Int)
}

pub type Usage {
  Usage(
    /// Whole input context: cached reads and new cache writes included.
    input_tokens: Int,
    output_tokens: Int,
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    /// Cache writes the provider splits by TTL, when it reports the split.
    cache_write_5m_tokens: Option(Int),
    cache_write_1h_tokens: Option(Int),
    /// Tokens the provider names as reasoning, separate from its output
    /// count when it does. Antigravity folds thoughts into output and also
    /// reports the thought count here.
    reasoning_tokens: Option(Int),
  )
}

/// Usage as a provider reports it, with cached reads when it names them.
/// Chat Completions and the Responses API name the same fields differently.
pub fn usage_decoder(
  input_tokens: String,
  output_tokens: String,
  input_tokens_details: String,
  output_tokens_details: String,
) -> decode.Decoder(Usage) {
  use input <- decode.field(input_tokens, decode.int)
  use output <- decode.field(output_tokens, decode.int)
  use details <- decode.optional_field(
    input_tokens_details,
    None,
    decode.optional(cached_tokens_decoder()),
  )
  use reasoning <- decode.optional_field(
    output_tokens_details,
    None,
    decode.optional(reasoning_tokens_decoder()),
  )
  decode.success(Usage(
    input,
    output,
    option.flatten(details),
    None,
    None,
    None,
    option.flatten(reasoning),
  ))
}

fn cached_tokens_decoder() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "cached_tokens",
    None,
    decode.optional(decode.int),
    decode.success,
  )
}

fn reasoning_tokens_decoder() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "reasoning_tokens",
    None,
    decode.optional(decode.int),
    decode.success,
  )
}

/// The cost that a provider reported for one call, in US dollars. A gateway can
/// name more than one figure for the same call: a plan that covered the call
/// still says what it counted, and a call that the plan included still has a
/// list price. A reader names only the figures that it was told to read, and a
/// zero is never one of them. OpenCode reports `cost: 0` for a call that its
/// plan covered and names the allowance instead.
pub type Cost {
  Cost(
    /// Money charged to a balance or a key.
    charged_usd: Option(Float),
    /// Money counted against a plan that is already paid for: a Copilot AI
    /// credit or an OpenCode Go allowance.
    counted_usd: Option(Float),
    /// The list price of the call, when nothing was charged for it.
    listed_usd: Option(Float),
  )
}

pub type Finish {
  Complete
  ToolCalls
  LengthLimit
  /// The provider's filter blocked the reply, so anything it sent before is
  /// incomplete. `category` is the provider's own name for the policy, often
  /// one albedo does not know, and `explanation` is its text for a person.
  /// Build it with `content_filtered`.
  ContentFiltered(category: Option(String), explanation: Option(String))
  OtherFinish(String)
}

/// `ContentFiltered` with a blank category or explanation read as absent.
pub fn content_filtered(
  category: Option(String),
  explanation: Option(String),
) -> Finish {
  ContentFiltered(present_text(category), present_text(explanation))
}

fn present_text(text: Option(String)) -> Option(String) {
  case option.map(text, string.trim) {
    Some("") -> None
    trimmed -> trimmed
  }
}

pub type Turn {
  Turn(
    response_id: Option(String),
    output: List(ReplayItem),
    tool_calls: List(ToolCall),
    usage: Option(Usage),
    finish: Finish,
    /// How long the model spent thinking before it answered, when it did:
    /// each spell runs from the event before its thinking to the one after.
    thought_ms: Option(Int),
    /// The exact provider output index for each completed native tool call.
    /// This correlates streamed argument deltas with calls after provider ID
    /// deduplication without relying on list position.
    call_indices: List(#(String, Int)),
    /// The reply a later request continues the provider's kept conversation
    /// from (`ContinueThread`), when the provider kept one. A request that
    /// asked for a thread and was answered without one has none, whatever
    /// its `response_id`.
    thread: Option(String),
  )
}

pub type Event {
  Started(response_id: String)
  TextDelta(output_index: Int, content_index: Int, text: String)
  /// Reasoning text, streamed separately from the user-visible answer.
  ThinkingDelta(text: String)
  /// A tool call's id and name, sent once before its argument fragments when
  /// the provider names them. The id is the one the turn's `tool_calls` give
  /// the call at this output index, if the turn publishes it.
  CallStarted(output_index: Int, id: String, name: String)
  /// A fragment of a call's arguments; name is the tool it calls, or empty
  /// until the provider has said.
  ArgumentsDelta(output_index: Int, name: String, text: String)
  /// The response's headers arrived with this status: the provider accepted
  /// the request, and a 2xx one is generating it.
  Responded(status: Int)
  /// A response that is not 2xx arrived with these headers, before its body
  /// becomes the `Refused` error. A provider that reads its limits from headers
  /// (Claude's subscription rate limits) hears them here; everything else
  /// ignores it.
  RefusalHeaders(status: Int, headers: List(#(String, String)))
  /// What the provider has metered for the response so far, as its latest
  /// chunk reported it, so a call that fails midway still says what it cost.
  /// Anthropic's Messages meters the input before `Started`; Bedrock's
  /// Converse meters the whole reply at its end.
  Metered(usage: Usage, total_tokens: Option(Int))
  /// Which model build served the response, and the provider's trace id for
  /// it, when the provider names them.
  Served(model_version: Option(String), trace_id: Option(String))
  /// The cost that the provider reports for the call, when it names one beside
  /// its usage. GitHub Copilot bills a subscription in AI credits, and a
  /// per-token gateway brings its own price.
  Billed(cost: Cost)
}

/// The first response id starts the turn and stays its id. A provider that
/// names a different one on a later event is naming the response its own way,
/// not starting another: GitHub Copilot mints a fresh opaque id per event, and
/// the terminal one carries the turn's usage. Interleaving two responses cannot
/// reach here anyway, since one turn is one response body.
pub fn merge_response_id(
  current: Option(String),
  incoming: Option(String),
) -> #(Option(String), List(Event)) {
  case current, incoming {
    None, Some(id) -> #(Some(id), [Started(id)])
    _, _ -> #(current, [])
  }
}

pub type Control {
  Continue
  Stop
}

/// How far a request had come when its budget ran out. From
/// `AwaitingFirstEvent` on, the provider had accepted the request and was
/// generating it, billing for the work as it went.
pub type TimeoutPhase {
  Connecting
  AwaitingHeaders
  AwaitingFirstEvent
  Streaming
}

/// Whether the provider had accepted the request when it timed out.
pub fn accepted(phase: TimeoutPhase) -> Bool {
  case phase {
    Connecting | AwaitingHeaders -> False
    AwaitingFirstEvent | Streaming -> True
  }
}

/// The phase as request rows and messages spell it.
pub fn phase_name(phase: TimeoutPhase) -> String {
  case phase {
    Connecting -> "connecting"
    AwaitingHeaders -> "awaiting headers"
    AwaitingFirstEvent -> "awaiting the first event"
    Streaming -> "streaming"
  }
}

pub type Error {
  InvalidRequest(String)
  ConnectionError(String)
  /// No byte came for `waited_ms` while the request was in `phase`.
  Timeout(phase: TimeoutPhase, waited_ms: Int)
  Cancelled
  InvalidEvent(String)
  EventTooLarge
  UnexpectedEnd
  /// The model wrote the same text over and over until albedo stopped it.
  Looped
  Unsupported(String)
  /// The provider answered with a failure, decoded once by the wire that
  /// spoke to it. `status` is the HTTP status when one carried it; `detail` is
  /// the provider's own words, for people and logs, never for decisions.
  Refused(reason: Refusal, status: Option(Int), detail: String)
}

/// Why a provider refused or failed a request, in the terms generic code
/// decides on. A provider maps its own error vocabulary into these.
pub type Refusal {
  /// The key or token was wrong, expired or revoked.
  CredentialRejected
  /// The account may not use this provider until a person acts on it.
  AccountBlocked(block: Block)
  /// A rate or usage limit was reached.
  RateLimited(limit: RateLimit)
  /// The provider does not serve this model to this account, key or region.
  ModelUnavailable
  /// The request does not fit: its prompt overruns the model's context window,
  /// or its body the provider's size limit, which images reach long before the
  /// window. Compacting the history is the way out of both.
  ContextTooLong
  /// Reasoning replayed from earlier turns, such as a thought signature, was
  /// refused; the request may go again without it.
  ReplayRejected
  /// The request was refused for what it says; `category` is the provider's
  /// name for the policy, when it gives one.
  ContentRefused(category: Option(String))
  /// The provider is overloaded or briefly down; worth retrying.
  Unavailable
  /// Any other refusal of the request as sent.
  Rejected
  /// Any other failure on the provider's side.
  Failed
}

pub type Block {
  /// Suspended by the provider, with its own words and appeal link.
  Suspended(message: String, appeal: String)
  /// The provider wants the account verified at `url` first.
  NeedsVerification(url: String)
  /// The account has no access to this provider or model.
  NotEntitled
  /// The account's balance or credit ran out.
  OutOfCredit
}

/// What a limit said about the account that hit it. `limit` is None when the
/// provider did not say whose limit it was; `until_ms` is when it lifts, in
/// epoch milliseconds, and `scope` the quota it counts against, when named.
pub type RateLimit {
  RateLimit(limit: Option(Limit), until_ms: Option(Int), scope: Option(String))
}

pub type Limit {
  /// Seconds to minutes, e.g. a burst or tokens-per-minute cap.
  Brief
  /// Hours or more, e.g. a spent quota or an unpaid balance.
  Lasting
}
