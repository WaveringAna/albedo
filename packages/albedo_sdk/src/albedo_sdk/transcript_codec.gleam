//// The stored transcript row format, shared by history reads and the daemon's
//// transcript writes. Packed rows are foreign data. Decoding validates them and
//// attaches lazy image payload readers; it does not fetch stored images.

import albedo_bytes
import albedo_bytes/packed as compressed
import albedo_bytes/term_codec
import albedo_model as types
import albedo_process/pinned
import albedo_protect
import albedo_sdk/image_codec
import albedo_sdk/transcript
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A transcript row as source reads select it: seq, payload, timestamp,
/// provider, thought_ms, phase, stamped.
pub type SourceRow =
  #(
    Int,
    BitArray,
    Option(Int),
    Option(String),
    Option(Int),
    Option(String),
    Bool,
  )

/// Construct a source row from the generated SQLite projection.
pub fn stored_source(
  seq seq: Int,
  payload payload: BitArray,
  timestamp timestamp: Option(Int),
  provider provider: Option(String),
  thought_ms thought_ms: Option(Int),
  phase phase: Option(String),
  stamped stamped: Int,
) -> SourceRow {
  #(seq, payload, timestamp, provider, thought_ms, phase, stamped != 0)
}

/// One selected transcript row as its entry, keeping the row's source
/// reference and metadata. An undecodable payload is an invalid saved item.
pub fn sourced_entry(
  session: String,
  row: SourceRow,
  read: fn(String) -> Result(String, Nil),
) -> Result(transcript.SourcedEntry, String) {
  use input <- result.try(
    unpack(row.1, read)
    |> result.replace_error("invalid saved transcript item"),
  )
  Ok(transcript.SourcedEntry(
    transcript.SourceRef(session, row.0),
    transcript.Entry(
      input,
      row.2,
      row.3,
      row.4,
      Some(transcript.SourceRef(session, row.0)),
      row.5,
      row.6,
    ),
  ))
}

/// A packed row is `{1, Packed}`. These constructors spell the stored atoms,
/// so rows keep the bytes earlier daemons wrote. `images` are packed images from
/// `image_codec.pack`.
type Packed {
  User(text: String)
  Assistant(text: String)
  UserImage(text: String, images: List(Dynamic))
  ToolOutput(call_id: String, output: String, images: List(Dynamic))
  Replay(item: ReplayItem)
  ImageFit(note: Packed, source: String, image: Dynamic)
}

/// `{replay_item, Protocol, Value}`: a replay item without its JSON, which
/// unpacking rebuilds.
type ReplayItem {
  ReplayItem(protocol: types.Protocol, value: Dynamic)
}

/// A row's `payload` and `raw_bytes` columns: the packed row, or one
/// compressed frame and the size it decodes to.
pub type Stored {
  Stored(payload: BitArray, raw_bytes: Option(Int))
}

/// Keep the digested dictionary for the lifetime of this VM. Bump the key
/// with the dictionary version, never when a session opens or closes.
fn dictionary() -> compressed.Dictionary {
  let saved = pinned.new("albedo_sdk/transcript_codec")
  case pinned.get(saved, "d1") {
    Ok(value) -> value
    Error(Nil) -> {
      let value = compressed.dictionary()
      pinned.put(saved, "d1", value)
      value
    }
  }
}

/// The columns that save a packed row. Queries find images by scanning
/// payloads for their tags, so a row that holds a tag stays uncompressed, and
/// so does a row whose frame would hold one by chance.
pub fn store(row: BitArray) -> Stored {
  let plain = Stored(row, None)
  use <- bool.guard(when: image_codec.tagged(row), return: plain)
  case compressed.compress_transcript(dictionary(), row) {
    None -> plain
    Some(frame) ->
      case image_codec.tagged(frame) {
        True -> plain
        False -> Stored(frame, Some(bit_array.byte_size(row)))
      }
  }
}

/// The packed row a `payload` column holds. A damaged frame is an error.
pub fn stored_row(payload: BitArray) -> Result(BitArray, Nil) {
  case payload {
    <<0xFD2FB528:32-little, _:bytes>> | <<0xD1, _:bytes>> ->
      compressed.decompress_transcript(dictionary(), payload)
    _ -> Ok(payload)
  }
}

/// Pack one transcript input. A replay item is stored without its JSON.
pub fn pack(input: types.Input) -> BitArray {
  term_codec.encode(#(1, packed(input)))
}

fn packed(input: types.Input) -> Packed {
  case input {
    types.User(text) -> User(text)
    types.Assistant(text) -> Assistant(text)
    types.UserImage(text, images) ->
      UserImage(text, list.map(images, image_codec.pack))
    types.ToolOutput(id, output, images) ->
      ToolOutput(id, output, list.map(images, image_codec.pack))
    types.Replay(item) ->
      Replay(ReplayItem(types.replay_protocol(item), types.replay_value(item)))
  }
}

/// Pack an image fit row: its note, the source payload hash, and the fitted
/// image, which must already be stored.
pub fn pack_fit(note: String, source: String, image: types.Image) -> BitArray {
  term_codec.encode(#(1, ImageFit(User(note), source, image_codec.pack(image))))
}

/// Decode an image fit row with its image's reader attached. Any other row
/// is an error.
pub fn unpack_fit(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(transcript.ImageFit, Nil) {
  guarded(fn() {
    use row <- result.try(row(bytes))
    case row {
      #("image_fit", [note, source, image]) -> {
        use note <- result.try(user_note(note))
        use source <- result.try(binary_text(source))
        use image <- result.map(image_codec.load(image, read))
        transcript.ImageFit(note, source, image)
      }
      _ -> Error(Nil)
    }
  })
}

/// Decode a packed row. `read` fetches a stored image payload by hash when
/// the image is consumed. An image fit row reads as its note.
pub fn unpack(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(types.Input, Nil) {
  guarded(fn() {
    use row <- result.try(row(bytes))
    case row {
      #("user", [text]) -> binary_text(text) |> result.map(types.User)
      #("assistant", [text]) -> binary_text(text) |> result.map(types.Assistant)
      #("user_image", [text, images]) -> {
        use text <- result.try(binary_text(text))
        // Rows from before multiple images hold one image, not a list.
        let images = case list_of(images) {
          Ok(list) -> list
          Error(Nil) -> [images]
        }
        use images <- result.map(image_codec.load_all(images, read))
        types.UserImage(text, images)
      }
      // Tool outputs saved before tool images carry no image list.
      #("tool_output", [id, output]) -> {
        use id <- result.try(binary_text(id))
        use output <- result.map(binary_text(output))
        types.ToolOutput(id, output, [])
      }
      #("tool_output", [id, output, images]) -> {
        use id <- result.try(binary_text(id))
        use output <- result.try(binary_text(output))
        use images <- result.try(list_of(images))
        use images <- result.map(image_codec.load_all(images, read))
        types.ToolOutput(id, output, images)
      }
      #("replay", [item]) -> replay(item)
      #("image_fit", [note, source, _]) -> {
        use _ <- result.try(binary_text(source))
        user_note(note) |> result.map(types.User)
      }
      _ -> Error(Nil)
    }
  })
}

/// `{replay_item, responses, Value}` with a binary `type`, or
/// `{replay_item, chat_completions, Value}` for an assistant message.
fn replay(item: Dynamic) -> Result(types.Input, Nil) {
  case term_codec.tagged(item) {
    Ok(#("replay_item", [protocol, value])) ->
      case decode.run(protocol, atom.decoder()) |> result.map(atom.to_string) {
        Ok("responses") -> {
          use kind <- result.try(map_field(value, "type"))
          use _ <- result.map(term_codec.binary(kind))
          types.Replay(types.replay_item(types.Responses, value))
        }
        Ok("chat_completions") -> {
          use role <- result.try(map_field(value, "role"))
          case term_codec.binary(role) {
            Ok(<<"assistant">>) ->
              Ok(types.Replay(types.replay_item(types.ChatCompletions, value)))
            _ -> Error(Nil)
          }
        }
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Pack a list of inputs, each packed like a transcript row.
pub fn pack_list(inputs: List(types.Input)) -> BitArray {
  term_codec.encode(#(1, list.map(inputs, pack)))
}

/// Decode a packed list, failing the whole list on any malformed item. Every
/// item is decoded before the list fails.
pub fn unpack_list(
  bytes: BitArray,
  read: fn(String) -> Result(String, Nil),
) -> Result(List(types.Input), Nil) {
  let items = {
    let _preloaded = image_codec.preload()
    use term <- result.try(term_codec.decode_safe(bytes))
    use packed <- result.try(image_codec.version_one(term))
    list_of(packed)
  }
  case items {
    Ok(items) ->
      list.map(items, fn(item) {
        term_codec.binary(item) |> result.try(unpack(_, read))
      })
      |> result.all
    Error(Nil) -> Error(Nil)
  }
}

/// A packed tool output without its images: its call id, the row with the
/// elision marker appended to its text, and the hashes it referenced. A row
/// that holds no image is an error.
pub fn elide_tool_images(
  bytes: BitArray,
) -> Result(#(String, BitArray, List(String)), Nil) {
  use bytes <- result.try(stored_row(bytes))
  use row <- result.try(row(bytes))
  case row {
    #("tool_output", [id, output, images]) -> {
      use id <- result.try(binary_text(id))
      use output <- result.try(binary_text(output))
      use images <- result.try(list_of(images))
      case images {
        [] -> Error(Nil)
        _ -> {
          let elided =
            term_codec.encode(#(
              1,
              ToolOutput(id, image_codec.elision_marker(output), []),
            ))
          Ok(#(id, elided, image_codec.hashes(bytes)))
        }
      }
    }
    _ -> Error(Nil)
  }
}

/// The class of a valid row: `image_fit`, `user` for user text and images,
/// or `other`. Classification is derived from a valid payload, never from
/// its textual tags.
pub fn classify(bytes: BitArray) -> Result(String, Nil) {
  let read = fn(_) { Error(Nil) }
  use row <- result.try(row(bytes))
  case row {
    #("image_fit", [_, _, _]) ->
      unpack_fit(bytes, read) |> result.replace("image_fit")
    _ ->
      case unpack(bytes, read) {
        Ok(types.User(_)) | Ok(types.UserImage(..)) -> Ok("user")
        Ok(_) -> Ok("other")
        Error(Nil) -> Error(Nil)
      }
  }
}

/// The tag and fields of the row in `{1, Row}`. A row's packed images name
/// `image_codec`'s constructors, whose atoms a safe decode needs, and this
/// module names the rest.
fn row(bytes: BitArray) -> Result(#(String, List(Dynamic)), Nil) {
  let _preloaded = image_codec.preload()
  use bytes <- result.try(stored_row(bytes))
  use term <- result.try(term_codec.decode_safe(bytes))
  use row <- result.try(image_codec.version_one(term))
  term_codec.tagged(row)
}

/// The text of `{user, Text}`.
fn user_note(note: Dynamic) -> Result(String, Nil) {
  case term_codec.tagged(note) {
    Ok(#("user", [text])) -> binary_text(text)
    _ -> Error(Nil)
  }
}

/// A decode that crashes on foreign data is an invalid row.
fn guarded(run: fn() -> Result(a, Nil)) -> Result(a, Nil) {
  albedo_protect.attempt(run) |> result.unwrap(Error(Nil))
}

/// A binary, as Erlang's `is_binary/1` accepts it, validated as UTF-8 text.
fn binary_text(value: Dynamic) -> Result(String, Nil) {
  term_codec.binary(value) |> result.try(albedo_bytes.utf8)
}

fn list_of(value: Dynamic) -> Result(List(Dynamic), Nil) {
  case albedo_protect.attempt(fn() { list_length(value) }) {
    Ok(_) ->
      decode.run(value, decode.list(decode.dynamic))
      |> result.replace_error(Nil)
    Error(_) -> Error(Nil)
  }
}

/// The value under the binary key `key` of a map.
fn map_field(value: Dynamic, key: String) -> Result(Dynamic, Nil) {
  use <- bool.guard(when: !is_map(value), return: Error(Nil))
  decode.run(value, decode.at([key], decode.dynamic))
  |> result.replace_error(Nil)
}

/// `erlang:length/1` returns the length of a proper list and raises `badarg`
/// on improper lists and non-lists.
@external(erlang, "erlang", "length")
fn list_length(value: Dynamic) -> Int

@external(erlang, "erlang", "is_map")
fn is_map(value: Dynamic) -> Bool
