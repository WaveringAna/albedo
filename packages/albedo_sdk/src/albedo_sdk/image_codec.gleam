//// Historical image row encoding shared by transcript and cell storage.
//// Packed values are foreign data. Loading validates them and retains lazy
//// payload readers. It does not fetch stored images.
////
//// Image payloads live in the `images` table, keyed by the SHA-256 of their
//// base64 text. Transcript rows keep only that hash and the image metadata.
//// A packed image is `{image, Mime, Data, Width, Height, Bytes}`, or for a
//// clip with options `{clip, Mime, Data, Width, Height, Bytes, Options}`,
//// where `Options` is `{clip_options, Fps}`. `Data` is
//// `{stored_data, Hash, Size}`, or the legacy bare base64 binary. In memory,
//// `Data` is a `types.ImageData`, whose stored form carries its reader.
////
//// The packed shapes are spelled by private constructors here, so the bytes
//// are the ones earlier daemons wrote. Golden rows in
//// `test/fixtures/transcript-codec-golden.txt` pin them.

import albedo_bytes
import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_image
import albedo_model as types
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

/// Loads this module, whose code names the constructors packed images hold:
/// loading it creates their atoms, which a safe `binary_to_term` of a persisted
/// term needs (robot-docs/migrations.md, "Persisted terms"). A decoder calls it
/// before decoding, so a rename breaks the build instead of the decode.
pub fn preload() -> Nil {
  Nil
}

type ImageTerm {
  Image(
    mime: String,
    data: Dynamic,
    width: Dynamic,
    height: Dynamic,
    bytes: Dynamic,
  )
  Clip(
    mime: String,
    data: Dynamic,
    width: Dynamic,
    height: Dynamic,
    bytes: Dynamic,
    options: ClipOptions,
  )
}

type ClipOptions {
  ClipOptions(fps: Float)
}

/// `{stored_data, Hash, Size}`, a packed stored payload.
type StoredRef {
  StoredData(hash: String, size: Int)
}

/// `{held_data, File}`, a picture only its provider holds. `load` refuses
/// it: a held picture lives in one proxy request and is never saved.
type HeldRef {
  HeldData(file: String)
}

/// `{sha256, Hash}`, a payload in a fingerprint.
type Fingerprint {
  Sha256(hash: String)
}

/// Pack an image into the historical foreign row format without storing it.
/// Use `load_all` to validate packed values read back from storage.
pub fn pack(image: types.Image) -> Dynamic {
  let #(mime, width, height, bytes) = types.image_meta(image)
  let data = case types.image_data(image) {
    types.InlineData(data) -> dynamic.string(data)
    types.StoredData(hash, size, _) -> coerce(StoredData(hash, size))
    types.HeldData(file) -> coerce(HeldData(file))
  }
  term(mime, data, width, height, bytes, types.clip_fps(image))
}

/// a clip without a frame rate stays an Image, the shape earlier daemons wrote
fn term(
  mime: String,
  data: Dynamic,
  width: Int,
  height: Int,
  bytes: Int,
  fps: Option(Float),
) -> Dynamic {
  let #(width, height, bytes) = #(
    dynamic.int(width),
    dynamic.int(height),
    dynamic.int(bytes),
  )
  case fps {
    None -> coerce(Image(mime, data, width, height, bytes))
    Some(fps) ->
      coerce(Clip(mime, data, width, height, bytes, ClipOptions(fps)))
  }
}

/// Validate and decode every packed image, failing the whole list on malformed
/// data. Stored payloads retain lazy readers that call `read` with the blob key
/// when consumed; decoding does not read those payloads.
pub fn load_all(
  images: List(Dynamic),
  read: fn(String) -> Result(String, Nil),
) -> Result(List(types.Image), Nil) {
  list.try_map(images, load(_, read))
}

/// Validate and decode one packed image. A stored payload was validated as
/// canonical base64 when it was inserted, so only its shape and size are
/// checked here. An inline payload must match its metadata.
pub fn load(
  packed: Dynamic,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Image, Nil) {
  use #(mime, data, width, height, bytes, options) <- result.try(image_fields(
    packed,
  ))
  use mime <- result.try(binary_text(mime))
  use width <- result.try(integer(width))
  use height <- result.try(integer(height))
  use bytes <- result.try(integer(bytes))
  use fps <- result.try(clip_fps(options, mime))
  let max_size = types.max_encoded_bytes(mime)
  case term_codec.tagged(data) {
    Ok(#("stored_data", [hash, size])) ->
      case binary_text(hash), integer(size) {
        Ok(hash), Ok(size)
          if size > 0
          && size <= max_size
          && bytes > 0
          && size == 4 * { { bytes + 2 } / 3 }
        ->
          case bit_array.byte_size(<<hash:utf8>>) == 64 {
            True ->
              Ok(stored(mime, hash, size, read, width, height, bytes, fps))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    _ ->
      case binary_text(data) {
        Ok(data) ->
          case
            albedo_image.matches(
              data,
              albedo_image.Image(mime, width, height, bytes),
              types.max_bytes(mime),
            )
          {
            True ->
              Ok(
                coerce(term(
                  mime,
                  coerce(types.InlineData(data)),
                  width,
                  height,
                  bytes,
                  fps,
                )),
              )
            False -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
  }
}

fn clip_fps(
  options: Option(Dynamic),
  mime: String,
) -> Result(Option(Float), Nil) {
  case options {
    None -> Ok(None)
    Some(options) ->
      case term_codec.tagged(options), mime {
        Ok(#("clip_options", [fps])), "video/" <> _ ->
          case decode.run(fps, decode.float) {
            Ok(fps) if fps >. 0.0 -> Ok(Some(fps))
            _ -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
  }
}

fn stored(
  mime: String,
  hash: String,
  size: Int,
  read: fn(String) -> Result(String, Nil),
  width: Int,
  height: Int,
  bytes: Int,
  fps: Option(Float),
) -> types.Image {
  coerce(term(
    mime,
    coerce(types.StoredData(hash, size, fn() { read(hash) })),
    width,
    height,
    bytes,
    fps,
  ))
}

/// The input with its inline images moved into blobs `#(hash, base64)`,
/// and stored references in their place. Payloads that would need JSON
/// escaping stay inline, since a request writes a stored payload verbatim
/// between quotes.
pub fn externalize(
  input: types.Input,
  read: fn(String) -> Result(String, Nil),
) -> #(types.Input, List(#(String, String))) {
  case input {
    types.UserImage(text, images) -> {
      let #(images, blobs) = store_all(images, read)
      #(types.UserImage(text, images), blobs)
    }
    types.ToolOutput(id, text, images) -> {
      let #(images, blobs) = store_all(images, read)
      #(types.ToolOutput(id, text, images), blobs)
    }
    _ -> #(input, [])
  }
}

fn store_all(
  images: List(types.Image),
  read: fn(String) -> Result(String, Nil),
) -> #(List(types.Image), List(#(String, String))) {
  let pairs = list.map(images, store(_, read))
  #(
    list.map(pairs, fn(pair) { pair.0 }),
    list.flat_map(pairs, fn(pair) { pair.1 }),
  )
}

fn store(
  image: types.Image,
  read: fn(String) -> Result(String, Nil),
) -> #(types.Image, List(#(String, String))) {
  let #(mime, width, height, bytes) = types.image_meta(image)
  case types.image_data(image) {
    types.InlineData(data) ->
      store_inline(image, mime, width, height, bytes, data, read)
    types.StoredData(..) | types.HeldData(_) -> #(image, [])
  }
}

fn store_inline(
  image: types.Image,
  mime: String,
  width: Int,
  height: Int,
  bytes: Int,
  data: String,
  read: fn(String) -> Result(String, Nil),
) -> #(types.Image, List(#(String, String))) {
  let size = string.code_unit_size(data)
  let expected = 4 * { { bytes + 2 } / 3 }
  use <- bool.guard(
    when: size != expected || !albedo_image.base64_alphabet(data),
    return: #(image, []),
  )
  let hash = payload_hash(data)
  let fps = types.clip_fps(image)
  #(stored(mime, hash, size, read, width, height, bytes, fps), [#(hash, data)])
}

fn payload_hash(data: String) -> String {
  digest.hex(digest.sha256(<<data:utf8>>))
}

/// Historical compaction fingerprint, reading stored payloads when necessary.
pub fn legacy_fingerprint(value: a) -> Result(String, Nil) {
  legacy(coerce(value)) |> result.map(term_hash)
}

/// The term as it was before images were stored: payloads inline as bare
/// binaries. Reads every stored payload, and fails when one is missing.
fn legacy(term: Dynamic) -> Result(Dynamic, Nil) {
  transform(term, fn(parts) {
    let #(mime, payload, width, height, bytes) = parts
    case payload {
      Inline(data) ->
        Ok(coerce(Image(mime, dynamic.string(data), width, height, bytes)))
      Stored(_, read) ->
        case term_codec.tagged(read()) {
          Ok(#("ok", [data])) ->
            Ok(coerce(Image(mime, data, width, height, bytes)))
          _ -> Error(Nil)
        }
    }
  })
}

/// Any term with every image's payload replaced by its content hash, so equal
/// content fingerprints equally whether it is inline or stored. Terms without
/// images are returned unchanged.
pub fn canonical(term: a) -> Dynamic {
  canonical_parts(coerce(term), compile_pattern(["image", "clip"]))
}

/// `hashed`, walking only the parts of lists and tuples whose bytes spell
/// `tags`. Every image, clip and user_image tuple spells its tag, so a part
/// that does not holds no image and stays as it is, without the walk.
fn canonical_parts(term: Dynamic, tags: Dynamic) -> Dynamic {
  use <- bool.guard(matches(term_codec.encode(term), tags) == [], term)
  case is_list(term), term_codec.tagged(term), term_codec.tuple(term) {
    True, _, _ -> coerce(list.map(coerce(term), canonical_parts(_, tags)))
    _, Ok(#("image", _)), _
    | _, Ok(#("clip", _)), _
    | _, Ok(#("user_image", _)), _
    -> hashed(term)
    _, _, Ok(elements) ->
      dynamic.array(list.map(elements, canonical_parts(_, tags)))
    _, _, Error(Nil) -> hashed(term)
  }
}

/// `canonical` by walking the whole term, the reference its skips must match.
@internal
pub fn walked(term: a) -> Dynamic {
  hashed(coerce(term))
}

fn hashed(term: Dynamic) -> Dynamic {
  let hashed =
    transform(term, fn(parts) {
      let #(mime, payload, width, height, bytes) = parts
      let hash = case payload {
        Inline(data) -> payload_hash(data)
        Stored(hash, _) -> hash
      }
      Ok(coerce(Image(mime, coerce(Sha256(hash)), width, height, bytes)))
    })
  case hashed {
    Ok(term) -> term
    Error(Nil) -> {
      // nolint: avoid_panic -- Canonical image hashing callback always returns an Image tuple wrapped in Ok.
      panic as "canonical image hashing does not fail"
    }
  }
}

/// An in-memory image payload found while walking a term.
type Payload {
  Inline(data: String)
  Stored(hash: String, read: fn() -> Dynamic)
}

/// Rebuilds a term with every image payload mapped through `replace`.
/// Everything else keeps its structure. An image tuple whose payload is
/// neither inline nor stored is walked like any other tuple. A user message
/// with one image takes the shape rows had before messages held several,
/// so fingerprints saved then still match.
fn transform(
  term: Dynamic,
  replace: fn(#(String, Payload, Dynamic, Dynamic, Dynamic)) ->
    Result(Dynamic, Nil),
) -> Result(Dynamic, Nil) {
  case term_codec.tagged(term), term_codec.tuple(term) {
    Ok(#("user_image", [text, images])), _ ->
      case binary_text(text), single(images) {
        Ok(_), Ok(image) ->
          transform(image, replace)
          |> result.map(fn(image) {
            dynamic.array([
              atom.to_dynamic(atom.create("user_image")),
              text,
              image,
            ])
          })
        _, _ -> transform_elements(term, replace)
      }
    Ok(#("image", [mime, data, width, height, bytes])), _ ->
      case binary_text(mime), payload(data) {
        Ok(mime), Ok(payload) -> replace(#(mime, payload, width, height, bytes))
        _, _ -> transform_elements(term, replace)
      }
    Ok(#("clip", [mime, data, width, height, bytes, options])), _ ->
      case binary_text(mime), payload(data) {
        Ok(mime), Ok(payload) -> {
          use image <- result.try(
            replace(#(mime, payload, width, height, bytes)),
          )
          use fields <- result.map(term_codec.tuple(image))
          dynamic.array([
            atom.to_dynamic(atom.create("clip")),
            ..list.append(list.drop(fields, 1), [options])
          ])
        }
        _, _ -> transform_elements(term, replace)
      }
    _, Ok(_) -> transform_elements(term, replace)
    _, Error(Nil) ->
      case is_list(term), is_map(term) {
        True, _ ->
          list.try_map(coerce(term), transform(_, replace))
          |> result.map(coerce)
        _, True ->
          map_to_list(term)
          |> list.try_map(fn(pair) { transform(coerce(pair), replace) })
          |> result.map(fn(pairs) { map_from_list(pairs) })
        False, False -> Ok(term)
      }
  }
}

fn transform_elements(
  tuple: Dynamic,
  replace: fn(#(String, Payload, Dynamic, Dynamic, Dynamic)) ->
    Result(Dynamic, Nil),
) -> Result(Dynamic, Nil) {
  use elements <- result.try(term_codec.tuple(tuple))
  list.try_map(elements, transform(_, replace)) |> result.map(dynamic.array)
}

fn single(value: Dynamic) -> Result(Dynamic, Nil) {
  use <- bool.guard(when: !is_list(value), return: Error(Nil))
  case coerce(value) {
    [only] -> Ok(only)
    _ -> Error(Nil)
  }
}

/// `{inline_data, Data}` or `{stored_data, Hash, Size, Read}`.
fn payload(data: Dynamic) -> Result(Payload, Nil) {
  case term_codec.tagged(data) {
    Ok(#("inline_data", [inline])) -> binary_text(inline) |> result.map(Inline)
    Ok(#("stored_data", [hash, _, read])) ->
      binary_text(hash) |> result.map(Stored(_, coerce(read)))
    _ -> Error(Nil)
  }
}

/// Whether `payload` holds a tag that packed images carry, as a row's image or
/// as ordinary text.
pub fn tagged(payload: BitArray) -> Bool {
  first_match(payload, ["stored_data", "user_image", "inline_data"])
  != atom.to_dynamic(atom.create("nomatch"))
}

@external(erlang, "binary", "match")
fn first_match(payload: BitArray, tags: List(String)) -> Dynamic

/// The candidate hashes any payload holds verbatim, matching them all in
/// one scan of each payload.
pub fn referenced(
  payloads: List(BitArray),
  candidates: List(String),
) -> List(String) {
  use <- bool.guard(when: list.is_empty(candidates), return: [])
  let pattern = compile_pattern(candidates)
  let found =
    list.fold(payloads, set.new(), fn(seen, payload) {
      collect_matches(payload, pattern, seen)
    })
  list.filter(candidates, fn(hash) { set.contains(found, <<hash:utf8>>) })
}

fn collect_matches(
  payload: BitArray,
  pattern: Dynamic,
  seen: set.Set(BitArray),
) -> set.Set(BitArray) {
  list.fold(matches(payload, pattern), seen, fn(seen, match) {
    let #(start, length) = match
    case bit_array.slice(payload, start, length) {
      Ok(part) -> set.insert(seen, part)
      Error(Nil) -> seen
    }
  })
}

/// The hashes a packed row references, without attaching or validating.
pub fn hashes(payload: BitArray) -> List(String) {
  let row = {
    use term <- result.try(term_codec.decode_safe(payload))
    version_one(term) |> result.try(term_codec.tagged)
  }
  case row {
    Ok(#("user_image", [_, images])) ->
      case stored_hash(images) {
        Ok(hash) -> [hash]
        Error(Nil) -> stored_hashes(images)
      }
    Ok(#("tool_output", [_, _, images])) -> stored_hashes(images)
    Ok(#("image_fit", [_, _, image])) ->
      stored_hash(image) |> result.map(fn(hash) { [hash] }) |> result.unwrap([])
    _ -> []
  }
}

fn stored_hashes(images: Dynamic) -> List(String) {
  case is_list(images) {
    True -> list.filter_map(coerce(images), stored_hash)
    False -> []
  }
}

pub fn stored_hash(image: Dynamic) -> Result(String, Nil) {
  use #(_, data, _, _, _, _) <- result.try(image_fields(image))
  case term_codec.tagged(data) {
    Ok(#("stored_data", [hash, _])) -> binary_text(hash)
    _ -> Error(Nil)
  }
}

/// The base64 text of `data`, padded.
pub fn encode_base64(data: BitArray) -> String {
  bit_array.base64_encode(data, True)
}

/// A damaged legacy row fails migration without discarding its original
/// text.
pub fn decode_legacy_base64(data: String) -> Result(BitArray, Nil) {
  albedo_bytes.base64_decode(data)
}

/// The stable digest of a term: its deterministic external term format,
/// SHA-256, lowercase hex. Compaction fingerprints hash the same way.
pub fn term_hash(term: a) -> String {
  term_codec.encode_deterministic(term) |> digest.sha256 |> digest.hex
}

/// Append the historical unavailable-image notice to the supplied text.
pub fn elision_marker(text: String) -> String {
  text <> "\n[image elided and is no longer available]"
}

fn image_fields(
  value: Dynamic,
) -> Result(
  #(Dynamic, Dynamic, Dynamic, Dynamic, Dynamic, Option(Dynamic)),
  Nil,
) {
  case term_codec.tagged(value) {
    Ok(#("image", [mime, data, width, height, bytes])) ->
      Ok(#(mime, data, width, height, bytes, None))
    Ok(#("clip", [mime, data, width, height, bytes, options])) ->
      Ok(#(mime, data, width, height, bytes, Some(options)))
    _ -> Error(Nil)
  }
}

/// The row of `{1, Row}`, the only row version.
pub fn version_one(term: Dynamic) -> Result(Dynamic, Nil) {
  case term_codec.tuple(term) {
    Ok([version, row]) ->
      case decode.run(version, decode.int) {
        Ok(1) -> Ok(row)
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// A binary, as Erlang's `is_binary/1` accepts it, validated as UTF-8 text.
fn binary_text(value: Dynamic) -> Result(String, Nil) {
  term_codec.binary(value) |> result.try(albedo_bytes.utf8)
}

fn integer(value: Dynamic) -> Result(Int, Nil) {
  decode.run(value, decode.int) |> result.replace_error(Nil)
}

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool

@external(erlang, "maps", "to_list")
fn map_to_list(map: Dynamic) -> List(#(Dynamic, Dynamic))

@external(erlang, "maps", "from_list")
fn map_from_list(pairs: List(Dynamic)) -> Dynamic

@external(erlang, "binary", "compile_pattern")
fn compile_pattern(patterns: List(String)) -> Dynamic

@external(erlang, "binary", "matches")
fn matches(subject: BitArray, pattern: Dynamic) -> List(#(Int, Int))

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
