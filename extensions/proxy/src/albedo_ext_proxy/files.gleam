//// The files clients uploaded through the proxy. The bytes go straight to
//// the route's provider (`extension.Files`); the proxy keeps only a record
//// of each file it issued: the profile it went through, what it is, and when
//// it was last named. A request may name only a file this proxy issued, and
//// only through the profile that holds it.
////
//// A file unused for `kept_seconds` is deleted upstream, then forgotten, by
//// the sweep that follows each upload.

import albedo_bytes
import albedo_clock
import albedo_ext_proxy/generated/sql/files_sql
import albedo_model as types
import albedo_sdk/image
import albedo_sdk/storage
import albedo_wire/proxy as wire
import albedo_wire_http as http
import albedo_wire_media as media
import albedo_wire_mime as mime
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/json
import gleam/list
import gleam/result

/// The tables this module keeps.
pub const tables = ["proxy_files"]

/// A file nobody named for this long is deleted upstream: 30 days, as long
/// as the proxy keeps a turn.
pub const kept_seconds = 2_592_000

/// Naming a file refreshes its last use at most this often.
const touch_seconds = 86_400

/// The most files one sweep deletes.
const sweep_limit = 50

/// A file the proxy issued. `width` and `height` are 0 for one that is not a
/// picture albedo reads.
pub type Held {
  Held(
    id: String,
    profile: String,
    filename: String,
    mime_type: String,
    bytes: Int,
    width: Int,
    height: Int,
    created: Int,
  )
}

/// An upload as the client sent it: one multipart `file` part.
pub type Upload {
  Upload(filename: String, mime_type: String, bytes: BitArray)
}

/// The record of `upload`, stored upstream as `id` through `profile`.
pub fn held(upload: Upload, id: String, profile: String, now: Int) -> Held {
  let #(mime_type, width, height) = case image.picture_meta(upload.bytes) {
    Ok(meta) -> meta
    Error(Nil) -> #(upload.mime_type, 0, 0)
  }
  Held(
    id,
    profile,
    upload.filename,
    mime_type,
    bit_array.byte_size(upload.bytes),
    width,
    height,
    now,
  )
}

/// Records a file the proxy issued.
pub fn record(storage: storage.Storage, held: Held) -> Result(Nil, String) {
  storage.writing(storage, fn(db) {
    files_sql.insert_file(
      db:,
      id: held.id,
      profile: held.profile,
      filename: held.filename,
      mime_type: held.mime_type,
      bytes: held.bytes,
      width: held.width,
      height: held.height,
      now: held.created,
    )
  })
}

/// The records of the ids this proxy issued, marking them used.
pub fn named(
  storage: storage.Storage,
  ids: List(String),
  now: Int,
) -> Result(Dict(String, Held), String) {
  case ids {
    [] -> Ok(dict.new())
    ids -> {
      let ids = json.array(list.unique(ids), json.string) |> json.to_string
      storage.writing(storage, fn(db) {
        use <- storage.transaction(db)
        use rows <- result.try(files_sql.files_named(db:, ids:))
        use _ <- result.map(files_sql.touch_files(
          db:,
          now:,
          ids:,
          stale: now - touch_seconds,
        ))
        list.map(rows, fn(row) { #(row.id, from_row(row)) }) |> dict.from_list
      })
    }
  }
}

/// The record of `id`, without marking it used.
pub fn find(storage: storage.Storage, id: String) -> Result(Held, String) {
  let ids = json.array([id], json.string) |> json.to_string
  case storage.reading(storage, files_sql.files_named(db: _, ids:)) {
    Ok([row, ..]) -> Ok(from_row(row))
    Ok([]) -> Error("no file " <> id <> " was uploaded through this proxy")
    Error(reason) -> Error("uploaded files unavailable: " <> reason)
  }
}

/// The `limit` newest files, newest first.
pub fn newest(
  storage: storage.Storage,
  limit: Int,
) -> Result(List(Held), String) {
  storage.reading(storage, files_sql.newest_files(db: _, limit:))
  |> result.map(list.map(_, from_row))
}

/// Forgets a file, once it is gone upstream.
pub fn forget(storage: storage.Storage, id: String) -> Result(Nil, String) {
  storage.writing(storage, fn(db) { files_sql.delete_file(db:, id:) })
}

/// Deletes upstream, with `delete`, the files unused for `kept_seconds`,
/// oldest first and at most `sweep_limit`, forgetting each one that is
/// gone. A file `delete` fails stays for the next sweep. Answers the ids
/// forgotten.
pub fn sweep(
  storage: storage.Storage,
  now: Int,
  delete: fn(Held) -> Result(Nil, String),
) -> Result(List(String), String) {
  use unused <- result.map(
    storage.reading(storage, files_sql.unused_files(
      db: _,
      cutoff: now - kept_seconds,
      limit: sweep_limit,
    )),
  )
  list.filter_map(unused, fn(row) {
    let held = from_row(row)
    use _ <- result.try(delete(held) |> result.replace_error(Nil))
    forget(storage, held.id)
    |> result.replace(held.id)
    |> result.replace_error(Nil)
  })
}

fn from_row(row: files_sql.FileRow) -> Held {
  Held(
    row.id,
    row.profile,
    row.filename,
    row.mime_type,
    row.bytes,
    row.width,
    row.height,
    row.created,
  )
}

/// The picture a request names by `held`'s id, as its provider holds it.
pub fn picture(held: Held) -> Result(types.Image, String) {
  types.held_image(held.mime_type, held.id, held.width, held.height, held.bytes)
  |> result.replace_error(
    "file_id " <> held.id <> " is not a PNG, JPEG or WebP picture",
  )
}

/// A file's metadata as Anthropic's Files API describes one.
pub fn metadata(held: Held) -> wire.ProxyFile {
  wire.ProxyFile(
    id: held.id,
    filename: held.filename,
    mime_type: held.mime_type,
    size_bytes: held.bytes,
    created_at: albedo_clock.utc_iso(held.created * 1000),
    downloadable: False,
  )
}

/// The one `file` part of a multipart body under `content_type`.
pub fn upload(content_type: String, body: BitArray) -> Result(Upload, String) {
  use <- bool.guard(
    mime.base_type(content_type) != "multipart/form-data",
    Error("files must be uploaded as multipart/form-data"),
  )
  use boundary <- result.try(
    mime.parameter(content_type, "boundary")
    |> result.replace_error("multipart upload names no boundary"),
  )
  use parts <- result.try(
    media.parse_multipart_with(body, boundary, albedo_bytes.split_once)
    |> result.replace_error("malformed multipart upload"),
  )
  list.find_map(parts, file_part)
  |> result.replace_error("multipart upload has no file part")
}

fn file_part(part: media.Part) -> Result(Upload, Nil) {
  use disposition <- result.try(
    http.header(part.headers, "content-disposition")
    |> result.replace_error(Nil),
  )
  case mime.parameter(disposition, "name") {
    Ok("file") ->
      Ok(Upload(
        mime.parameter(disposition, "filename") |> result.unwrap("file"),
        http.header(part.headers, "content-type")
          |> result.unwrap("application/octet-stream"),
        part.bytes,
      ))
    _ -> Error(Nil)
  }
}
