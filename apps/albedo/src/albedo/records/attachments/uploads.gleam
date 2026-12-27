//// Files attached to chat inputs. Save bytes beside pasted text, under the
//// same retention policy, and add their paths to the model's message only.

import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/pastes
import albedo/records/storage/operations
import albedo_sdk/location
import albedo_sdk/note
import gleam/bit_array
import gleam/crypto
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
      let hash =
        crypto.hash(crypto.Sha256, file.bytes) |> bit_array.base16_encode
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
