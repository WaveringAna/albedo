//// Artifacts: web pages the agent made, every version of each, the files
//// they hold, and what each page saved or failed with. Files are stored once
//// by SHA-256, so a version that changes one file stores one file. Rows are
//// never deleted with their session; an artifact goes only when someone
//// deletes it from the gallery.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/generated/sql/versions_sql
import albedo_sdk/sessions as session_facts
import albedo_sdk/storage
import albedo_sqlite
import albedo_wire/artifacts as wire
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// The artifacts extension's storage handle.
pub type Store =
  storage.Storage

/// The tables the artifacts extension creates.
pub const tables = [
  "artifacts", "artifact_versions", "artifact_files", "artifact_uploads",
  "artifact_state", "artifact_errors",
]

pub type Error {
  Invalid(String)
  NotFound
  Storage(String)
}

/// One artifact as of its latest version.
pub type Artifact =
  ledger_sql.ArtifactRow

/// A file of a version: where it sits, which stored bytes it is, how many.
pub type File {
  File(path: String, hash: String, size: Int)
}

pub type Version {
  Version(
    version: Int,
    entry: String,
    files: List(File),
    cell: Option(String),
    created_at: Int,
    bytes: Int,
  )
}

/// A failure the page reported, as the page described it.
pub type Failure =
  ledger_sql.FailuresRow

const file_limit = 16_777_216

const version_limit = 67_108_864

const file_count_limit = 2000

pub const state_limit = 1_048_576

const kept_failures = 20

/// How long a file a save uploaded, or found already stored, outlives every
/// version that named it. A save names its files only after uploading them,
/// so a delete in between must not collect them. An abandoned upload is
/// collected by the first delete after this window.
const upload_grace_ms = 3_600_000

fn stored_version(row: versions_sql.VersionRow) -> Result(Version, String) {
  json.parse(row.manifest, manifest_decoder())
  |> result.map(fn(files) {
    Version(row.version, row.entry, files, row.cell, row.created_at, row.bytes)
  })
  |> result.replace_error("invalid stored artifact manifest")
}

fn manifest_decoder() -> decode.Decoder(List(File)) {
  decode.dict(decode.string, {
    use hash <- decode.field("hash", decode.string)
    use size <- decode.field("size", decode.int)
    decode.success(#(hash, size))
  })
  |> decode.map(fn(files) {
    files
    |> dict.to_list
    |> list.map(fn(file) { File(file.0, file.1.0, file.1.1) })
    |> list.sort(fn(a, b) { string.compare(a.path, b.path) })
  })
}

fn manifest(files: List(File)) -> String {
  files
  |> list.map(fn(file) {
    #(
      file.path,
      json.object([
        #("hash", json.string(file.hash)),
        #("size", json.int(file.size)),
      ]),
    )
  })
  |> json.object
  |> json.to_string
}

fn storage_error(result: Result(a, String)) -> Result(a, Error) {
  result.map_error(result, Storage)
}

// Ids are short enough to type into a cell; the key is the capability that
// serves an artifact's pages, so it is long and random.
const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"

fn new_id() -> String {
  crypto.strong_random_bytes(12)
  |> bytes_list
  |> list.map(fn(byte) {
    bit_array.slice(<<alphabet:utf8>>, byte % 36, 1)
    |> result.unwrap(<<"a":utf8>>)
  })
  |> bit_array.concat
  |> bit_array.to_string
  |> result.unwrap("")
}

fn bytes_list(bytes: BitArray) -> List(Int) {
  case bytes {
    <<byte, rest:bits>> -> [byte, ..bytes_list(rest)]
    _ -> []
  }
}

fn new_key() -> String {
  crypto.strong_random_bytes(16) |> bit_array.base16_encode |> string.lowercase
}

pub fn hash(data: BitArray) -> String {
  crypto.hash(crypto.Sha256, data)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// Whether `text` names an artifact: twelve lowercase letters or digits.
pub fn valid_id(text: String) -> Bool {
  string.code_unit_size(text) == 12
  && list.all(string.to_graphemes(text), string.contains(alphabet, _))
}

fn valid_hash(text: String) -> Bool {
  string.code_unit_size(text) == 64
  && list.all(string.to_graphemes(text), string.contains("0123456789abcdef", _))
}

/// A relative path inside a version: `/`-separated, no empty, `.` or `..`
/// segment, nothing under `.albedo/` (the bridge's own paths), at most 512
/// bytes.
pub fn valid_path(path: String) -> Bool {
  let segments = string.split(path, "/")
  path != ""
  && string.code_unit_size(path) <= 512
  && !string.contains(path, "\\")
  && !string.contains(path, "\u{0}")
  && list.all(segments, fn(segment) {
    segment != "" && segment != "." && segment != ".."
  })
  && list.first(segments) != Ok(".albedo")
}

fn valid_title(title: String) -> Result(String, Error) {
  let title = string.trim(title)
  let length = scalars.length(title)
  case length {
    0 -> Error(Invalid("an artifact needs a title"))
    _ if length > 200 ->
      Error(Invalid("an artifact title is at most 200 characters"))
    _ -> Ok(title)
  }
}

/// The hashes among `hashes` no stored file has, in the order given. The
/// stored ones are marked uploaded now, so a delete keeps them for the save
/// that will name them.
pub fn missing(
  store: Store,
  hashes: List(String),
) -> Result(List(String), Error) {
  use <- bool.guard(
    !list.all(hashes, valid_hash),
    Error(Invalid("a file hash is 64 lowercase hex characters (SHA-256)")),
  )
  use <- bool.guard(
    list.length(hashes) > file_count_limit,
    Error(Invalid("a version holds at most 2000 files")),
  )
  let now = albedo_clock.system_ms()
  use stored <- result.try(
    storage.query(store, fn(db) {
      storage.transaction(db, fn() {
        list.try_map(hashes |> list.unique, fn(hash) {
          use found <- result.try(ledger_sql.missing(db: db, hash: hash))
          // The caller will name these without uploading them.
          use _ <- result.map(case found {
            [] -> Ok(Nil)
            _ -> ledger_sql.mark_upload(db:, hash:, now:)
          })
          found
        })
      })
    })
    |> storage_error,
  )
  let stored = list.flatten(stored)
  Ok(list.filter(hashes, fn(hash) { !list.contains(stored, hash) }))
}

/// Stores one file's bytes under their hash and marks them uploaded now;
/// storing them again only renews the mark.
pub fn put(
  store: Store,
  expected: String,
  data: BitArray,
) -> Result(Nil, Error) {
  let size = bit_array.byte_size(data)
  use <- bool.guard(
    size > file_limit,
    Error(Invalid("a file is at most 16 MiB")),
  )
  use <- bool.guard(
    hash(data) != expected,
    Error(Invalid("the file's bytes do not match its hash")),
  )
  storage.query(store, fn(db) {
    storage.transaction(db, fn() {
      use _ <- result.try(ledger_sql.put(
        db: db,
        expected: Some(expected),
        size: size,
        data: data,
      ))
      ledger_sql.mark_upload(db:, hash: expected, now: albedo_clock.system_ms())
    })
  })
  |> storage_error
}

/// What a save asks for. `id` is `None` to make a new artifact. `files` is
/// the whole tree of the new version, or `None` to only rename.
pub type Save {
  Save(
    id: Option(String),
    title: Option(String),
    entry: Option(String),
    files: Option(List(File)),
    session: String,
    workspace: String,
    cell: Option(String),
  )
}

fn check_files(files: List(File), entry: String) -> Result(Int, Error) {
  let paths = list.map(files, fn(file) { file.path })
  let bytes = int.sum(list.map(files, fn(file) { file.size }))
  case list.find(paths, fn(path) { !valid_path(path) }) {
    Ok(path) ->
      Error(Invalid(
        "\""
        <> scalars.take(path, 200)
        <> "\" is not a relative path inside the artifact (no leading /, no . or .. segments, not under .albedo/)",
      ))
    Error(_) ->
      case
        files == [],
        list.length(files) > file_count_limit,
        list.length(list.unique(paths)) != list.length(paths),
        bytes > version_limit,
        list.contains(paths, entry)
      {
        True, _, _, _, _ ->
          Error(Invalid("an artifact needs at least one file"))
        _, True, _, _, _ -> Error(Invalid("a version holds at most 2000 files"))
        _, _, True, _, _ -> Error(Invalid("a path appears twice"))
        _, _, _, True, _ -> Error(Invalid("a version holds at most 64 MiB"))
        _, _, _, _, False ->
          Error(Invalid(
            "the entry file \"" <> entry <> "\" is not among the files",
          ))
        _, _, _, _, True -> Ok(bytes)
      }
  }
}

/// Saves a new artifact or its next version, in one transaction: every file
/// must already be stored, with the size the manifest says.
pub fn save(store: Store, save: Save) -> Result(#(Artifact, Bool), Error) {
  use title <- result.try(case save.title {
    Some(title) -> valid_title(title) |> result.map(Some)
    None -> Ok(None)
  })
  storage.query(store, fn(db) {
    // A storage failure or a refusal rolls back what was written.
    storage.transaction_with(db, Storage, fn() { transact(db, save, title) })
  })
  |> result.try(fn(saved) {
    get(store, saved.0) |> result.map(fn(artifact) { #(artifact, saved.1) })
  })
}

fn transact(
  db: sqlight.Connection,
  save: Save,
  title: Option(String),
) -> Result(#(String, Bool), Error) {
  let now = albedo_clock.system_ms()
  case save.id {
    None -> {
      use title <- result.try(option.to_result(
        title,
        Invalid("an artifact needs a title"),
      ))
      use files <- result.try(option.to_result(
        save.files,
        Invalid("an artifact needs at least one file"),
      ))
      let entry = option.unwrap(save.entry, "index.html")
      use bytes <- result.try(check_files(files, entry))
      use _ <- result.try(stored(db, files))
      let id = new_id()
      use _ <- result.try(
        ledger_sql.insert_artifact(
          db: db,
          id: Some(id),
          key: new_key(),
          session: save.session,
          workspace: save.workspace,
          title: title,
          now: now,
        )
        |> storage_error,
      )
      use _ <- result.try(insert_version(
        db,
        id,
        1,
        entry,
        files,
        bytes,
        save.cell,
        now,
      ))
      Ok(#(id, True))
    }
    Some(id) -> {
      use current <- result.try(
        ledger_sql.read_current_version_entry(db: db, id: id)
        |> storage_error
        |> albedo_sqlite.first(missing: NotFound),
      )
      case save.files {
        None -> {
          use title <- result.try(option.to_result(
            title,
            Invalid("give the next version's files, or a new title"),
          ))
          use _ <- result.try(
            ledger_sql.rename_artifact(db: db, title: title, now: now, id: id)
            |> storage_error,
          )
          Ok(#(id, False))
        }
        Some(files) -> {
          let entry = option.unwrap(save.entry, current.entry)
          use bytes <- result.try(check_files(files, entry))
          use _ <- result.try(stored(db, files))
          let version = current.version + 1
          use _ <- result.try(insert_version(
            db,
            id,
            version,
            entry,
            files,
            bytes,
            save.cell,
            now,
          ))
          use _ <- result.try(
            ledger_sql.advance_version(db:, version:, title:, now:, id:)
            |> storage_error,
          )
          Ok(#(id, False))
        }
      }
    }
  }
}

fn insert_version(
  db: sqlight.Connection,
  id: String,
  version: Int,
  entry: String,
  files: List(File),
  bytes: Int,
  cell: Option(String),
  now: Int,
) -> Result(Nil, Error) {
  ledger_sql.insert_version(
    db: db,
    id: id,
    version: version,
    entry: entry,
    manifest: manifest(files),
    bytes: bytes,
    cell: cell,
    now: now,
  )
  |> storage_error
}

// Every file is uploaded before the version naming it is saved, with the
// size the manifest claims.
fn stored(db: sqlight.Connection, files: List(File)) -> Result(Nil, Error) {
  list.try_each(files, fn(file) {
    use sizes <- result.try(
      ledger_sql.stored(db: db, hash: file.hash)
      |> storage_error,
    )
    case sizes {
      [size] if size == file.size -> Ok(Nil)
      [_] -> Error(Invalid(file.path <> ": its size does not match its bytes"))
      _ -> Error(Invalid(file.path <> ": its bytes were never uploaded"))
    }
  })
}

pub fn get(store: Store, id: String) -> Result(Artifact, Error) {
  storage.snapshot(store, ledger_sql.get(db: _, id: id))
  |> storage_error
  |> albedo_sqlite.first(missing: NotFound)
}

/// Artifacts newest change first, after the `(updated_at, id)` a previous
/// page ended on, optionally only one session's.
pub fn page(
  store: Store,
  after: Option(#(Int, String)),
  limit: Int,
  session: Option(String),
) -> Result(List(Artifact), Error) {
  let cursor = case after {
    None -> []
    Some(#(at, id)) -> [
      #(ledger_sql.page_cursor_predicate, [
        sqlight.int(at),
        sqlight.text(id),
      ]),
    ]
  }
  let predicates = case session {
    None -> cursor
    Some(session) -> [
      #(ledger_sql.page_session_predicate, [sqlight.text(session)]),
      ..cursor
    ]
  }
  storage.snapshot(store, ledger_sql.page(db: _, predicates:, limit:))
  |> storage_error
}

/// Every version, newest first.
pub fn history(store: Store, id: String) -> Result(List(Version), Error) {
  storage.snapshot(store, versions_sql.history(db: _, id: id))
  |> result.try(list.try_map(_, stored_version))
  |> storage_error
}

/// One version; `None` asks for the latest.
pub fn version(
  store: Store,
  id: String,
  version: Option(Int),
) -> Result(Version, Error) {
  storage.snapshot(store, fn(db) {
    versions_sql.version(db:, id:, version:)
    |> result.try(list.try_map(_, stored_version))
  })
  |> storage_error
  |> albedo_sqlite.first(missing: NotFound)
}

/// The version a frame names (`None` for the latest), when its key is the
/// artifact's.
pub fn framed(
  store: Store,
  id: String,
  key: String,
  number: Option(Int),
) -> Result(#(Artifact, Version), Error) {
  use artifact <- result.try(get(store, id))
  use <- bool.guard(
    !crypto.secure_compare(<<artifact.key:utf8>>, <<key:utf8>>),
    Error(NotFound),
  )
  use found <- result.try(version(store, id, number))
  Ok(#(artifact, found))
}

/// The artifact's latest version number, one row read, for a tab that waits
/// on it.
pub fn latest(store: Store, id: String) -> Result(Int, Error) {
  storage.snapshot(store, ledger_sql.latest(db: _, id: id))
  |> storage_error
  |> albedo_sqlite.first(missing: NotFound)
}

/// The stored bytes of one file.
pub fn data(store: Store, hash: String) -> Result(BitArray, Error) {
  storage.snapshot(store, ledger_sql.data(db: _, hash: hash))
  |> storage_error
  |> albedo_sqlite.first(missing: NotFound)
}

/// What the page last saved to its `localStorage`, as JSON text.
pub fn state(store: Store, id: String) -> Result(String, Error) {
  storage.snapshot(store, ledger_sql.state(db: _, id: id))
  |> storage_error
  |> result.map(fn(rows) { list.first(rows) |> result.unwrap("{}") })
}

pub fn set_state(
  store: Store,
  id: String,
  state: Dict(String, String),
) -> Result(Nil, Error) {
  let text = wire.encode_artifact_state(state) |> json.to_string
  use <- bool.guard(
    string.code_unit_size(text) > state_limit,
    Error(Invalid("a page saves at most 1 MiB")),
  )
  storage.query(store, fn(db) {
    ledger_sql.set_state(
      db:,
      id: Some(id),
      text:,
      updated_at: albedo_clock.system_ms(),
    )
  })
  |> storage_error
}

/// Keeps one failure, and only the newest twenty per artifact.
pub fn record_failure(
  store: Store,
  id: String,
  failure: Failure,
) -> Result(Nil, Error) {
  storage.query(store, fn(db) {
    storage.transaction(db, fn() {
      use _ <- result.try(ledger_sql.insert_failure_report(
        db: db,
        id: id,
        version: failure.version,
        at: failure.at,
        message: failure.message,
        source: failure.source,
        line: failure.line,
        column: failure.column,
        stack: failure.stack,
      ))
      ledger_sql.prune_failure_reports(
        db: db,
        id: id,
        kept_failures: kept_failures,
      )
    })
  })
  |> storage_error
}

/// The page's recorded failures, oldest first.
pub fn failures(store: Store, id: String) -> Result(List(Failure), Error) {
  storage.snapshot(store, ledger_sql.failures(db: _, id: id))
  |> storage_error
}

/// Removes an artifact, its versions, state and failures, and every file no
/// other version still names and no save uploaded within `upload_grace_ms`.
pub fn delete(store: Store, id: String) -> Result(Nil, Error) {
  use _ <- result.try(get(store, id))
  let cutoff = albedo_clock.system_ms() - upload_grace_ms
  storage.query(store, fn(db) {
    storage.transaction(db, fn() {
      use _ <- result.try(
        list.try_each(
          [
            ledger_sql.delete_versions,
            ledger_sql.delete_state,
            ledger_sql.delete_failures,
            ledger_sql.delete_artifact,
          ],
          fn(delete) { delete(db, id) },
        ),
      )
      use _ <- result.try(ledger_sql.delete_expired_uploads(
        db: db,
        cutoff: cutoff,
      ))
      ledger_sql.delete_unreferenced_files(db: db)
    })
  })
  |> storage_error
}

/// Display names for sessions, and which of them no longer exist.
pub fn sessions(
  store: Store,
  ids: List(String),
) -> Result(Dict(String, Option(String)), Error) {
  session_facts.names(store, ids)
  |> storage_error
  |> result.map(fn(found) {
    list.map(found, fn(names) {
      #(names.id, case shown(names) {
        "" -> None
        label -> Some(label)
      })
    })
    |> dict.from_list
  })
}

/// The name someone gave a session, else its family name, else a title
/// other than the default one.
fn shown(names: session_facts.Names) -> String {
  case names.given, names.family, names.title {
    "", Some(family), _ -> family
    "", None, "new session" -> ""
    "", None, title -> title
    given, _, _ -> given
  }
}
