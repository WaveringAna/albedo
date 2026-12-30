//// Frames and archive text as snapcompact's tables hold them. A frame is its
//// PNG and a long archive is one compressed frame, each in a nullable column
//// beside the text column older rows still use. A filled binary column leaves
//// the text column empty.

import albedo_bytes/digest
import albedo_bytes/packed
import albedo_ext_snapcompact/generated/sql/extension_sql
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// SHA-256 of `data` in hex. A frame's hash is this over its base64 text, the
/// identity its image has in a request.
pub fn text_hash(data: String) -> String {
  digest.sha256(<<data:utf8>>) |> digest.hex
}

/// A cached frame's base64 text, from its PNG or from an older row's text.
/// Fails for a missing row and for one that does not match its hash.
pub fn frame_data(
  db: sqlight.Connection,
  key: String,
) -> Result(String, String) {
  use rows <- result.try(extension_sql.read_data(db:, key:))
  case rows {
    [] -> Error("the cached frame is missing")
    [row, ..] -> {
      let data = case row.png {
        Some(png) -> bit_array.base64_encode(png, True)
        None -> row.data
      }
      case text_hash(data) == row.hash {
        True -> Ok(data)
        False -> Error("the cached frame does not match its hash")
      }
    }
  }
}

/// Saves a session's archive, replacing the one before it.
pub fn save_archive(
  db: sqlight.Connection,
  session session: String,
  users users: Int,
  fingerprint fingerprint: String,
  text text: String,
  dropped dropped: Int,
) -> Result(Nil, String) {
  let #(text, packed) = packed.text(text)
  extension_sql.save_archive(
    db:,
    session: Some(session),
    users:,
    fingerprint:,
    text:,
    dropped:,
    packed:,
  )
}

/// A session's saved archive with its whole text in `text`, or no rows. Fails
/// when the compressed text does not decode.
pub fn load_archive(
  db: sqlight.Connection,
  session: String,
) -> Result(List(extension_sql.LoadArchiveRow), String) {
  use rows <- result.try(extension_sql.load_archive(db:, session:))
  use row <- list.try_map(rows)
  packed.read_text(row.text, row.packed)
  |> result.map(fn(text) {
    extension_sql.LoadArchiveRow(..row, text:, packed: None)
  })
  |> result.replace_error("the saved snapcompact archive is corrupt")
}
