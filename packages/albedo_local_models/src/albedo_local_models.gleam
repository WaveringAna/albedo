//// Pinned Hugging Face models on this machine. A model is a repository, a
//// revision and the SHA-256 of each file it needs. `look` says cheaply what is
//// already here, and `ensure` returns verified files, downloading only the
//// missing ones.
////
//// Files come from albedo's own folder or from a Hugging Face cache, which this
//// module only reads: other tools own it and can clean it at any time.

import albedo_bytes/digest
import albedo_file
import albedo_file/info
import albedo_http
import albedo_local_models/internal/download
import gleam/bool
import gleam/crypto
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A model pinned to one revision of a Hugging Face repository.
pub type Model {
  Model(repository: String, revision: String, files: List(File))
}

/// A file of a model: its path in the repository, its size, and its SHA-256 in
/// lowercase hex.
pub type File {
  File(path: String, bytes: Int, sha256: String)
}

/// Where models are kept and how to reach Hugging Face.
pub type Store {
  Store(
    /// Albedo's own model folder.
    folder: String,
    /// Hugging Face caches to read, in order. See `caches`.
    caches: List(String),
    /// Where to download from, normally `hugging_face`.
    origin: String,
    /// The options for each connection, made in the process that downloads.
    connection: fn() -> albedo_http.Options,
    /// Free bytes on the disk that holds a folder.
    free: fn(String) -> Result(Int, String),
  )
}

pub const hugging_face = "https://huggingface.co"

pub type Owner {
  Albedo
  HuggingFace
}

pub type Found {
  Found(file: File, path: String, owner: Owner)
}

/// What is on this machine, judged by names and sizes alone.
pub type Look {
  Look(
    found: List(Found),
    /// Bytes still to download. 0 means that nothing is missing.
    missing: Int,
  )
}

pub type Progress {
  /// Files are being read to check their SHA-256.
  Checking
  /// Bytes here so far, of all the bytes this download needs.
  Downloading(done: Int, total: Int)
}

pub type Failure {
  /// The server could not be reached or the transfer broke off. What arrived
  /// is kept, and the next `ensure` continues from it.
  Interrupted
  /// The server answered with this status.
  Refused(status: Int)
  /// The download does not match the pinned file. It was deleted.
  Mismatched(path: String)
  /// The disk needs `needed` more bytes than it had, `free`.
  DiskFull(needed: Int, free: Int)
  /// The model folder could not be written.
  Unwritable
}

/// The Hugging Face caches this machine may have, most specific first: the
/// folder from albedo's settings, then those the Hugging Face tools would use.
/// The daemon may not share the environment of the person's shell, so the usual
/// folder stays in the list whatever the variables say.
pub fn caches(
  setting: Option(String),
  home: String,
  lookup: fn(String) -> Option(String),
) -> List(String) {
  let variable = fn(name, rest) {
    case lookup(name) {
      Some("") | None -> None
      Some(folder) -> Some(folder <> rest)
    }
  }
  [
    setting,
    variable("HF_HUB_CACHE", ""),
    variable("HUGGINGFACE_HUB_CACHE", ""),
    variable("HF_HOME", "/hub"),
    variable("XDG_CACHE_HOME", "/huggingface/hub"),
    Some("~/.cache/huggingface/hub"),
  ]
  |> option.values
  |> list.map(fn(folder) {
    case folder {
      "~/" <> rest -> albedo_file.join(home, rest)
      _ -> folder
    }
  })
  |> list.unique
}

/// What is here, without reading any file. Cheap enough to call whenever a
/// client asks.
pub fn look(store: Store, model: Model) -> Look {
  let found =
    list.filter_map(model.files, fn(file) {
      list.first(candidates(store, model, file))
    })
  Look(found:, missing: missing_bytes(store, model, absent(model, found)))
}

/// Every file of `model`, verified, in the order the model lists them.
/// Downloads what is missing or damaged. Calls for one repository take turns,
/// so a second caller waits for the first one's download and shares it.
///
/// Kill the calling process to cancel. What arrived is kept.
pub fn ensure(
  store: Store,
  model: Model,
  report: fn(Progress) -> Nil,
) -> Result(List(Found), Failure) {
  let folder = folder(store, model)
  use <- locked(folder)
  report(Checking)
  let found =
    list.filter_map(model.files, fn(file) {
      list.find(candidates(store, model, file), intact)
    })
  let absent = absent(model, found)
  use <- bool.guard(absent == [], Ok(found))
  use _ <- result.try(
    albedo_file.ensure_directory(folder) |> result.replace_error(Unwritable),
  )
  use _ <- result.try(room(store, folder, missing_bytes(store, model, absent)))
  use _ <- result.try(fetch_all(store, model, absent, report))
  report(Checking)
  // Check every file before reporting one, so all the damaged ones go now.
  use fetched <- result.map(list.map(absent, install(folder, _)) |> result.all)
  prune(folder, model)
  list.filter_map(model.files, fn(file) {
    list.find(list.append(found, fetched), fn(here) { here.file == file })
  })
}

/// Deletes albedo's copy of `model`, finished or partial. A Hugging Face cache
/// is left alone.
pub fn remove(store: Store, model: Model) -> Result(Nil, Failure) {
  let folder = folder(store, model)
  use <- locked(folder)
  use <- bool.guard(!albedo_file.is_directory(folder), Ok(Nil))
  albedo_file.delete_tree(folder) |> result.replace_error(Unwritable)
}

fn locked(
  folder: String,
  run: fn() -> Result(a, Failure),
) -> Result(a, Failure) {
  albedo_file.with_lock(folder, albedo_file.Forever, run)
  |> result.unwrap(Error(Interrupted))
}

fn folder(store: Store, model: Model) -> String {
  albedo_file.join(store.folder, dashed(model.repository))
}

/// `owner/name` as one folder name, as the Hugging Face cache writes it.
fn dashed(repository: String) -> String {
  string.replace(repository, "/", "--")
}

fn own_path(folder: String, file: File) -> String {
  albedo_file.join(folder, file.sha256)
}

fn partial_path(folder: String, file: File) -> String {
  own_path(folder, file) <> ".partial"
}

/// Files of the right size where `file` could be, best first. A cache names a
/// large file by its SHA-256 and links to it from the revision. Where links do
/// not work, only the revision has the file.
fn candidates(store: Store, model: Model, file: File) -> List(Found) {
  let cached =
    list.flat_map(store.caches, fn(cache) {
      let repository =
        albedo_file.join(cache, "models--" <> dashed(model.repository))
      [
        albedo_file.join_all([repository, "blobs", file.sha256]),
        albedo_file.join_all([
          repository,
          "snapshots",
          model.revision,
          file.path,
        ]),
      ]
    })
  [
    Found(file, own_path(folder(store, model), file), Albedo),
    ..list.map(cached, Found(file, _, HuggingFace))
  ]
  |> list.filter(fn(found) { size(found.path) == Some(file.bytes) })
}

fn absent(model: Model, found: List(Found)) -> List(File) {
  list.filter(model.files, fn(file) {
    !list.any(found, fn(here) { here.file == file })
  })
}

fn missing_bytes(store: Store, model: Model, absent: List(File)) -> Int {
  let folder = folder(store, model)
  int.sum(list.map(absent, fn(file) { file.bytes - held(folder, file) }))
}

/// Bytes of an earlier download that `file` can continue from.
fn held(folder: String, file: File) -> Int {
  case size(partial_path(folder, file)) {
    Some(bytes) if bytes <= file.bytes -> bytes
    _ -> 0
  }
}

fn size(path: String) -> Option(Int) {
  case info.read(path) {
    Ok(info.Info(kind: info.Regular, size:, ..)) -> Some(size)
    _ -> None
  }
}

fn intact(found: Found) -> Bool {
  sha256(found.path) == Ok(found.file.sha256)
}

const read_size = 1_048_576

fn sha256(path: String) -> Result(String, Nil) {
  use read <- albedo_file.with_reader(path, read_ahead: 0, open_error: Nil)
  hash(read, crypto.new_hasher(crypto.Sha256))
}

fn hash(
  read: albedo_file.Reader,
  hasher: crypto.Hasher,
) -> Result(String, Nil) {
  case read(read_size) {
    Error(Nil) -> Error(Nil)
    Ok(<<>>) -> Ok(digest.hex(crypto.digest(hasher)))
    Ok(bytes) -> hash(read, crypto.hash_chunk(hasher, bytes))
  }
}

/// Refuses a download the disk has no room for. A disk whose free space cannot
/// be read is tried anyway.
fn room(store: Store, folder: String, needed: Int) -> Result(Nil, Failure) {
  case store.free(folder) {
    Ok(free) if free < needed -> Error(DiskFull(needed:, free:))
    _ -> Ok(Nil)
  }
}

fn fetch_all(
  store: Store,
  model: Model,
  files: List(File),
  report: fn(Progress) -> Nil,
) -> Result(Nil, Failure) {
  let folder = folder(store, model)
  let total = int.sum(list.map(files, fn(file) { file.bytes }))
  list.try_each(files, fn(file) {
    let others =
      list.filter(files, fn(other) { other != file })
      |> list.map(held(folder, _))
      |> int.sum
    let url =
      string.join(
        [
          store.origin,
          model.repository,
          "resolve",
          model.revision,
          file.path,
        ],
        "/",
      )
    download.resume(
      store.connection(),
      store.origin,
      url,
      partial_path(folder, file),
      file.bytes,
      fn(done) { report(Downloading(others + done, total)) },
    )
    |> result.map_error(fn(failure) {
      case failure {
        download.Interrupted -> Interrupted
        download.Refused(status) -> Refused(status)
        download.TooLong -> {
          albedo_file.delete(partial_path(folder, file))
          Mismatched(file.path)
        }
        download.Unwritable -> Unwritable
      }
    })
  })
}

/// Moves a finished download into place once its SHA-256 matches.
fn install(folder: String, file: File) -> Result(Found, Failure) {
  let partial = partial_path(folder, file)
  let found = Found(file, own_path(folder, file), Albedo)
  case intact(Found(..found, path: partial)) {
    True ->
      albedo_file.move(partial, found.path)
      |> result.replace(found)
      |> result.replace_error(Unwritable)
    False -> {
      albedo_file.delete(partial)
      Error(Mismatched(file.path))
    }
  }
}

/// Deletes files in albedo's folder that `model` no longer pins, such as those
/// of an older revision.
fn prune(folder: String, model: Model) -> Nil {
  let pinned = list.map(model.files, fn(file) { file.sha256 })
  info.list(folder)
  |> result.unwrap([])
  |> list.filter(fn(name) { !list.contains(pinned, name) })
  |> list.each(fn(name) { albedo_file.delete(albedo_file.join(folder, name)) })
}
