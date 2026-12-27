//// Files attached to chat inputs. Save bytes beside pasted text, under the
//// same retention policy, and add their paths to the model's message only.

import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/pastes
import albedo/records/storage/operations
import albedo_file
import albedo_sdk/location
import albedo_sdk/note
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub const max_files = 10

pub const max_bytes = 20_971_520

pub type Upload {
  Upload(name: String, data: String)
}

/// A file whose name, encoding and size were accepted.
pub opaque type Checked {
  Checked(name: String, bytes: BitArray)
}

/// Check every file before the input writes anything, pasted text included.
pub fn check(
  files: List(Upload),
  workspace: location.Location,
) -> Result(List(Checked), Refusal) {
  use _ <- result.try(case workspace {
    location.Local(_) -> Ok(Nil)
    location.Remote(..) -> Error(refusal.AttachmentWorkspaceUnsupported)
  })
  use checked <- result.try(
    list.try_map(files, fn(file) {
      use bytes <- result.try(
        bit_array.base64_decode(file.data)
        |> result.replace_error(refusal.AttachmentInvalid(
          "attached file is not valid base64",
        )),
      )
      case valid_name(file.name) {
        True -> Ok(Checked(file.name, bytes))
        False ->
          Error(refusal.AttachmentInvalid(
            "attached file must have a plain filename",
          ))
      }
    }),
  )
  let total =
    list.fold(checked, 0, fn(total, file) {
      total + bit_array.byte_size(file.bytes)
    })
  case total <= max_bytes {
    True -> Ok(checked)
    False -> Error(refusal.AttachmentsTooLarge)
  }
}

/// Save checked files and name their paths in the model's text. The display
/// metadata holds each name and decoded size, never the path. Content-addressed
/// names keep a conflicting concurrent admission from overwriting an accepted
/// input's file; a later write failure can leave earlier files behind.
pub fn expand(
  text: String,
  files: List(Checked),
  home: String,
  session: String,
  input: String,
) -> Result(#(String, List(operations.FileMetadata)), String) {
  use paths <- result.try(
    list.try_map(files, fn(file) {
      let hash = digest(file.bytes)
      let path =
        string.join(
          [
            home,
            "pastes",
            session,
            input <> "-" <> hash <> extension(file.name),
          ],
          "/",
        )
      use _ <- result.map(write(path, file.bytes))
      "Attached file " <> quoted(file.name) <> ": " <> quoted(path)
    }),
  )
  let metadata =
    list.map(files, fn(file) {
      operations.FileMetadata(file.name, bit_array.byte_size(file.bytes))
    })
  case paths {
    [] -> Ok(#(text, metadata))
    _ ->
      // Session titles and previews use the person's prose, not storage paths.
      Ok(#(
        text
          <> "\n\n"
          <> note.wrap("attachments", "\n" <> string.join(paths, "\n") <> "\n"),
        metadata,
      ))
  }
}

/// Only the committed display identifies uploads. Its matching model note
/// supplies the edit nonce and hash, never a path to open directly.
pub fn read(
  home: String,
  session: String,
  input: String,
  files: List(operations.FileMetadata),
  text: String,
  index: Int,
) -> Result(BitArray, Refusal) {
  let missing = refusal.ContentUnknown("entry attachment was not found")
  use <- bool.guard(index < 0 || index >= max_files, Error(missing))
  use <- bool.guard(!valid_name(session) || !valid_name(input), Error(missing))
  use file <- result.try(
    list.drop(files, index) |> list.first |> result.replace_error(missing),
  )
  use <- bool.guard(file.bytes < 0 || file.bytes > max_bytes, Error(missing))
  let prefix = session <> "/" <> input <> "-"
  use #(suffix, hash) <- result.try(
    saved_suffix(text, list.length(files), index, file.name, prefix)
    |> result.replace_error(missing),
  )
  use bytes <- result.try(
    albedo_file.read_within(home <> "/pastes", prefix <> suffix, file.bytes)
    |> result.map_error(fn(error) {
      case error {
        albedo_file.Unreadable(_) ->
          refusal.Unavailable("could not read entry attachment")
        _ -> missing
      }
    }),
  )
  case bit_array.byte_size(bytes) == file.bytes && digest(bytes) == hash {
    True -> Ok(bytes)
    False -> Error(missing)
  }
}

fn saved_suffix(
  text: String,
  count: Int,
  index: Int,
  name: String,
  prefix: String,
) -> Result(#(String, String), Nil) {
  // Earlier notes, including lookalikes typed by the user, are not this upload.
  use tail <- result.try(string.split(text, "\n\n<system-note") |> list.last)
  use body <- result.try(note.body("attachments", "<system-note" <> tail))
  let lines = string.split(body, "\n")
  use <- bool.guard(list.length(lines) != count + 2, Error(Nil))
  use line <- result.try(list.drop(lines, index + 1) |> list.first)
  let label = "Attached file " <> quoted(name) <> ": "
  use <- bool.guard(!string.starts_with(line, label), Error(Nil))
  use path <- result.try(
    json.parse(string.remove_prefix(line, label), decode.string)
    |> result.replace_error(Nil),
  )
  // A session move copies the files without rewriting historical messages.
  let parts = string.split(path, "/pastes/" <> prefix)
  use suffix <- result.try(case list.reverse(parts) {
    [suffix, _, ..] -> Ok(suffix)
    _ -> Error(Nil)
  })
  let ext = extension(name)
  use <- bool.guard(!string.ends_with(suffix, ext), Error(Nil))
  case string.split(string.remove_suffix(suffix, ext), "-") {
    [hash] -> checked_suffix("", hash, ext)
    [edit, hash] -> {
      use <- bool.guard(string.code_unit_size(edit) != 32, Error(Nil))
      use _ <- result.try(bit_array.base16_decode(edit))
      checked_suffix(edit <> "-", hash, ext)
    }
    _ -> Error(Nil)
  }
}

fn checked_suffix(
  edit: String,
  hash: String,
  ext: String,
) -> Result(#(String, String), Nil) {
  use <- bool.guard(string.code_unit_size(hash) != 64, Error(Nil))
  use _ <- result.try(bit_array.base16_decode(hash))
  Ok(#(edit <> hash <> ext, hash))
}

fn digest(bytes: BitArray) -> String {
  crypto.hash(crypto.Sha256, bytes) |> bit_array.base16_encode
}

// A filename can contain '<system-note'; keep it JSON data inside our note.
fn quoted(text: String) -> String {
  json.to_string(json.string(text)) |> string.replace("<", "\\u003c")
}

fn extension(name: String) -> String {
  let suffix = string.split(name, ".") |> list.last |> result.unwrap("")
  case
    string.contains(name, ".")
    && string.code_unit_size(suffix) <= 16
    && suffix != ""
    && list.all(string.to_graphemes(suffix), string.contains(
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
      _,
    ))
  {
    True -> "." <> suffix
    False -> ""
  }
}

fn valid_name(name: String) -> Bool {
  name != ""
  && name != "."
  && name != ".."
  && string.code_unit_size(name) <= 255
  && !list.any(["/", "\\", "\u{0}", "\n", "\r"], string.contains(name, _))
}

fn write(path: String, bytes: BitArray) -> Result(Nil, String) {
  pastes.save(path, bytes)
}
