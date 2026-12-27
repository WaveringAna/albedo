import albedo/platform/host/disk
import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/pastes
import albedo_file
import albedo_model as types
import albedo_process/lock
import albedo_sdk/image
import gleam/bit_array
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// a day is enough to finish a message, and frees an abandoned draft's bytes.
pub const retention_seconds = 86_400

/// room for about a dozen full-size clips, across every session.
const max_bytes = 268_435_456

type Saving {
  Saving(home: String)
}

pub type Upload {
  Upload(image: types.Image, written_seconds: Int)
}

pub fn media(mime_type: String, data: String) -> Result(types.Image, Refusal) {
  use inspected <- result.try(
    image.media_from_base64(data) |> result.replace_error(refusal.ImageInvalid),
  )
  case types.image_meta(inspected).0 == mime_type {
    True -> Ok(inspected)
    False -> Error(refusal.ImageInvalid)
  }
}

/// expired uploads go first. they never count against the bound.
pub fn save(
  home: String,
  session: String,
  id: String,
  mime_type: String,
  bytes: BitArray,
  now: Int,
) -> Result(Upload, Refusal) {
  use checked <- result.try(media(
    mime_type,
    bit_array.base64_encode(bytes, True),
  ))
  let root = disk.join(home, "uploads")
  let _pruned = pastes.prune_tree(root, now - retention_seconds)
  let path = path(home, session, id)
  // read, bound check and write share one lock per home, or two uploads race
  // for one id or the last room.
  lock.hold(Saving(home), lock.Forever, fn() {
    keep(root, path, checked, bytes, now)
  })
  |> result.replace_error(refusal.Unavailable("could not save an upload"))
  |> result.flatten
}

fn keep(
  root: String,
  path: String,
  checked: types.Image,
  bytes: BitArray,
  now: Int,
) -> Result(Upload, Refusal) {
  use kept <- result.try(kept(path, now) |> refusal.storage)
  case kept {
    Some(#(existing, written)) if existing == bytes ->
      Ok(Upload(checked, written))
    Some(_) -> Error(refusal.IdConflict)
    None -> {
      use <- bool.guard(
        staged_bytes(root) + bit_array.byte_size(bytes) > max_bytes,
        Error(refusal.UploadsFull),
      )
      use _ <- result.try(pastes.save(path, bytes) |> refusal.storage)
      // use the file's mtime: expiry reads it, and it can be past `now`.
      case disk.regular_file(path) {
        Ok(file) -> Ok(Upload(checked, file.modified_seconds))
        Error(Nil) -> Error(refusal.Unavailable("could not read an upload"))
      }
    }
  }
}

pub fn read(
  home: String,
  session: String,
  id: String,
  now: Int,
) -> Result(types.Image, Refusal) {
  use kept <- result.try(kept(path(home, session, id), now) |> refusal.storage)
  case kept {
    Some(#(bytes, _)) ->
      image.media_from_base64(bit_array.base64_encode(bytes, True))
      |> result.replace_error(refusal.ImageInvalid)
    None -> Error(refusal.UploadUnknown)
  }
}

pub fn consume(home: String, session: String, ids: List(String)) -> Nil {
  list.each(ids, fn(id) { disk.delete(path(home, session, id)) })
}

pub fn forget(home: String, session: String) -> Nil {
  let folder = string.join([home, "uploads", session], "/")
  let _forgotten =
    lock.hold(Saving(home), lock.Forever, fn() {
      list.each(disk.list(folder), fn(name) {
        disk.delete(disk.join(folder, name))
      })
      disk.remove_empty_directory(folder)
    })
  Nil
}

pub fn prune(home: String, now: Int) -> Int {
  pastes.prune_tree(disk.join(home, "uploads"), now - retention_seconds)
}

fn path(home: String, session: String, id: String) -> String {
  string.join([home, "uploads", session, id], "/")
}

fn kept(path: String, now: Int) -> Result(Option(#(BitArray, Int)), String) {
  case disk.regular_file(path) {
    Ok(file) if file.modified_seconds > now - retention_seconds ->
      case albedo_file.read_optional(path) {
        Ok(Some(bytes)) -> Ok(Some(#(bytes, file.modified_seconds)))
        Ok(None) -> Ok(None)
        Error(Nil) -> Error("could not read an upload")
      }
    _ -> Ok(None)
  }
}

fn staged_bytes(root: String) -> Int {
  list.fold(disk.list(root), 0, fn(total, session) {
    let folder = disk.join(root, session)
    list.fold(disk.list(folder), total, fn(total, name) {
      case disk.regular_file(disk.join(folder, name)) {
        Ok(file) -> total + file.size
        Error(Nil) -> total
      }
    })
  })
}
