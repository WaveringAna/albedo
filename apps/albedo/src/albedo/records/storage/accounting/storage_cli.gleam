//// Standalone storage helpers. Never initialize or migrate application storage.

import albedo/generated/sql/records/storage/accounting/storage_cli/legacy_sql
import albedo/generated/sql/records/storage/accounting/storage_cli_sql
import albedo/generated/sql/records/storage/sessions/session_bytes_sql
import albedo/generated/sql/workspace/worktree_sql
import albedo/platform/host/disk
import albedo/records/storage/accounting/storage_report
import albedo/records/storage/sessions/session_bytes
import albedo/workspace/worktree/artifacts
import albedo_bytes/text
import albedo_clock
import albedo_file
import albedo_protect
import albedo_sdk/generated/sql/store_sql
import albedo_sqlite
import albedo_sqlite/generated/sql/schema_sql
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

/// What identifies a file's contents between two reads: its device, inode,
/// size, and POSIX modification time.
pub opaque type FileIdentity {
  FileIdentity(device: Int, inode: Int, size: Int, modified: Int)
}

/// The command line's plain arguments.
pub fn arguments() -> List(String) {
  list.map(get_plain_arguments(), charlist.to_string)
}

/// The identity of the regular file at `path`, without following a final
/// symbolic link, or `None` when nothing is there.
fn identity(path: String) -> Result(Option(FileIdentity), String) {
  case disk.link_info(path) {
    Ok(disk.LinkInfo(disk.Regular, size, modified, device, inode)) ->
      Ok(Some(FileIdentity(device, inode, size, modified)))
    Ok(_) -> Error("expected a regular file: " <> path)
    Error("enoent") -> Ok(None)
    Error(reason) -> Error(reason <> ": " <> path)
  }
}

fn bytes(identity: FileIdentity) -> Int {
  identity.size
}

fn copy(source: String, destination: String) -> Result(Nil, String) {
  albedo_file.copy(source, destination)
  |> result.map_error(fn(err) { atom.to_string(err.reason) <> ": " <> source })
}

pub fn remove(path: String) -> Result(Nil, String) {
  albedo_file.remove(path)
  |> result.map_error(fn(err) { atom.to_string(err.reason) <> ": " <> path })
}

/// The reason of an `{error, Reason}` answer.
fn error_reason(answer: Dynamic) -> Result(Dynamic, Nil) {
  let decoder = {
    use tag <- decode.field(0, atom.decoder())
    use reason <- decode.field(1, decode.dynamic)
    case tag == atom.create("error") {
      True -> decode.success(reason)
      False -> decode.failure(reason, "error")
    }
  }
  case is_tuple(answer) {
    True -> decode.run(answer, decoder) |> result.replace_error(Nil)
    False -> Error(Nil)
  }
}

fn reason_name(reason: Dynamic) -> String {
  case decode.run(reason, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> albedo_protect.describe(reason)
  }
}

fn lock_path(database: String) -> String {
  albedo_file.join(albedo_file.dirname(database), "daemon.lock")
}

fn database_uri(path: String, mode: String) -> String {
  let encoded = quote(albedo_file.absolute(path), charlist.from_string("/"))
  "file:" <> encoded <> "?mode=" <> mode
}

/// One line from standard input, `None` at its end.
fn read_line() -> Result(Option(String), String) {
  let line = get_line("")
  case line == atom.to_dynamic(atom.create("eof")), error_reason(line) {
    True, _ -> Ok(None)
    False, Ok(reason) -> Error(reason_name(reason))
    False, Error(Nil) ->
      case text.to_string(line) {
        Ok(decoded) -> Ok(Some(decoded))
        Error(Nil) -> Error("invalid utf-8 input")
      }
  }
}

/// Halt when the owner closes standard input. Start this only after both
/// protocol lines have been consumed. Halting the VM stops SQLite work as well
/// as BEAM processes and releases the home lock.
fn watch_owner() -> Nil {
  let _watcher = process.spawn_unlinked(drain_owner)
  Nil
}

fn drain_owner() -> Nil {
  let chars = get_chars("", 4096)
  case
    chars == atom.to_dynamic(atom.create("eof"))
    || result.is_ok(error_reason(chars))
  {
    True -> halt(1)
    False -> drain_owner()
  }
}

@external(erlang, "erlang", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "init", "get_plain_arguments")
fn get_plain_arguments() -> List(charlist.Charlist)

@external(erlang, "uri_string", "quote")
fn quote(text: String, safe: charlist.Charlist) -> String

@external(erlang, "io", "get_line")
fn get_line(prompt: String) -> Dynamic

@external(erlang, "io", "get_chars")
fn get_chars(prompt: String, count: Int) -> Dynamic

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

type SessionBytes {
  SessionBytes(id: String, bytes: Int)
}

type Authorization {
  Authorization(apply: Bool, vacuum: Bool, before: Int, free_pages: Int)
}

pub fn main(
  arguments: List(String),
  claim_home: fn(String) -> Result(Nil, sqlight.Error),
) -> Nil {
  let outcome = case arguments {
    ["storage", "inspect", database, scratch] ->
      inspect(database, scratch, False)
    ["storage", "inspect-owned", database, scratch] ->
      inspect(database, scratch, True)
    ["storage", "worktrees", home, "preview"] -> worktrees(home, False)
    ["storage", "worktrees", home, "apply"] -> {
      use _ <- result.try(
        claim_home(home)
        |> result.replace_error(
          "cannot lock home for cleanup; stop the daemon before applying worktree gc",
        ),
      )
      worktrees(home, True)
    }
    ["storage", "maintain", home] -> maintain(home, claim_home, remove, vacuum)
    _ ->
      Error(
        "usage: albedo-daemon storage inspect <database> <scratch-directory> | storage maintain <home>",
      )
  }
  finish(outcome)
}

pub fn finish(outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(_) -> halt(0)
    Error(error) -> {
      io.println_error(error)
      halt(1)
    }
  }
}

fn required_identity(path: String) -> Result(FileIdentity, String) {
  use found <- result.try(identity(path))
  case found {
    Some(value) -> Ok(value)
    None -> Error("file disappeared: " <> path)
  }
}

fn inspect(path: String, scratch: String, owned: Bool) -> Result(Nil, String) {
  let lock = lock_path(path)
  use found <- result.try(case owned {
    True -> Ok(None)
    False -> identity(lock)
  })
  use report <- result.try(case found {
    None -> copy_snapshot(path, scratch)
    Some(_) ->
      with_database(lock, "ro", fn(connection) {
        // A shared home lock excludes startup without changing the lock file.
        case storage_cli_sql.probe_shared_lock(db: connection) {
          Ok(_) -> copy_snapshot(path, scratch)
          Error(sqlight.SqlightError(code: sqlight.Busy, ..))
          | Error(sqlight.SqlightError(code: sqlight.Locked, ..)) ->
            read_snapshot(path)
          Error(error) -> Error(error.message)
        }
      })
  })
  io.println(json.to_string(report))
  Ok(Nil)
}

fn read_snapshot(path: String) -> Result(json.Json, String) {
  with_database(path, "ro", fn(connection) {
    use _ <- result.try(storage_cli_sql.enable_query_only(db: connection))
    use _ <- result.try(store_sql.begin_read(db: connection))
    // Closing the connection ends this read transaction, including on failure.
    projection(connection)
  })
}

fn copy_snapshot(path: String, scratch: String) -> Result(json.Json, String) {
  snapshot_with(path, scratch, copy)
}

/// The offline report of the database at `path`, read from a copy of it and
/// its WAL in `scratch`, or an error when the files changed while `copy`
/// copied them. A file's identity alone cannot tell: its time has one-second
/// precision, a checkpoint rewrites the database in place, and a restarted
/// WAL is rewritten from its start at the same size. So each live file must
/// also still hold exactly the bytes copied from it, read again after both
/// copies; the live files are only read, never opened with SQLite, which
/// would create `-shm` in the inspected home. A test passes a copy that lets
/// a writer act between files.
pub fn snapshot_with(
  path: String,
  scratch: String,
  copy: fn(String, String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  copy_files(path, scratch, copy)
}

fn copy_files(
  path: String,
  scratch: String,
  copy: fn(String, String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  let sources = [path, path <> "-wal"]
  use before <- result.try(list.try_map(sources, identity))
  use _ <- result.try(case before {
    [None, ..] ->
      Error("database disappeared before offline inspection; retry the report")
    _ -> Ok(Nil)
  })
  let snapshot = scratch <> "/albedo.sqlite"
  use _ <- result.try(
    list.zip(list.zip(sources, before), [snapshot, snapshot <> "-wal"])
    |> list.try_each(fn(entry) {
      let #(#(source, found), target) = entry
      case found {
        None -> Ok(Nil)
        Some(_) -> copy(source, target)
      }
    }),
  )
  use after <- result.try(list.try_map(sources, identity))
  use unchanged <- result.try(
    list.zip(list.zip(sources, before), [snapshot, snapshot <> "-wal"])
    |> list.try_fold(before == after, fn(unchanged, entry) {
      let #(#(source, found), target) = entry
      case unchanged, found {
        False, _ | _, None -> Ok(unchanged)
        True, Some(_) -> same_bytes(source, target)
      }
    }),
  )
  use _ <- result.try(case unchanged {
    True -> Ok(Nil)
    False ->
      Error(
        "storage changed while copying the offline snapshot; retry the report or query the running daemon",
      )
  })
  read_snapshot(snapshot)
}

/// Whether the files at `a` and `b` hold the same bytes, read a mebibyte at
/// a time.
fn same_bytes(a: String, b: String) -> Result(Bool, String) {
  use left <- albedo_file.with_reader(
    a,
    read_ahead: 0,
    open_error: "cannot read " <> a,
  )
  use right <- albedo_file.with_reader(
    b,
    read_ahead: 0,
    open_error: "cannot read " <> b,
  )
  compare_chunks(left, right)
}

fn compare_chunks(
  left: albedo_file.Reader,
  right: albedo_file.Reader,
) -> Result(Bool, String) {
  case left(1_048_576), right(1_048_576) {
    Ok(<<>>), Ok(<<>>) -> Ok(True)
    Ok(x), Ok(y) if x == y -> compare_chunks(left, right)
    Ok(_), Ok(_) -> Ok(False)
    _, _ -> Error("cannot read the offline snapshot's sources")
  }
}

fn with_database(
  path: String,
  mode: String,
  run: fn(sqlight.Connection) -> Result(a, String),
) -> Result(a, String) {
  use connection <- result.try(
    sqlight.open(database_uri(path, mode))
    |> result.map_error(fn(error) {
      case error.message {
        "" -> "could not open SQLite database: " <> path
        message -> message
      }
    }),
  )
  let outcome = run(connection)
  let _closed = albedo_sqlite.close(connection)
  outcome
}

/// The offline report's database half, read on `connection`.
pub fn projection(connection: sqlight.Connection) -> Result(json.Json, String) {
  use tables <- result.try(schema_sql.table_names(db: connection))
  use session_columns <- result.try(
    session_bytes.require_columns(connection, "sessions", ["id"]),
  )
  use _ <- result.try(
    session_bytes.require_columns(connection, "transcript", [
      "session",
      "payload",
    ]),
  )
  // Older layouts kept the pinned prompt on the session row.
  let sessions = case list.contains(session_columns, "pinned_context") {
    True ->
      legacy_sql.pinned_session_sizes(db: connection)
      |> result.map(list.map(_, fn(row) { SessionBytes(row.id, row.bytes) }))
    False ->
      session_bytes_sql.session_identities(db: connection)
      |> result.map(list.map(_, SessionBytes(_, 0)))
  }
  use sessions <- result.try(
    sessions
    |> result.replace_error(
      "unsupported storage layout: invalid session identity; use a compatible daemon to inspect this database",
    ),
  )
  let identities = list.map(sessions, fn(session) { session.id })
  use _ <- result.try(case list.any(identities, fn(id) { id == "" }) {
    True ->
      Error(
        "unsupported storage layout: invalid session identity; use a compatible daemon to inspect this database",
      )
    False -> Ok(Nil)
  })
  use _ <- result.try(
    case list.length(list.unique(identities)) == list.length(identities) {
      True -> Ok(Nil)
      False ->
        Error(
          "unsupported storage layout: duplicate session identities; use a compatible daemon to inspect this database",
        )
    },
  )
  use totals <- result.try(session_bytes.totals(
    connection,
    tables,
    session_bytes.Historical,
  ))
  let has_images = list.contains(tables, "images")
  use _ <- result.try(case has_images {
    True -> session_bytes.require_columns(connection, "images", ["data"])
    False -> Ok([])
  })
  use #(images, pages) <- result.try(storage_report.database_totals(
    connection,
    has_images,
  ))
  Ok(
    json.object([
      #(
        "sessions",
        json.array(sessions, fn(session) {
          json.object([
            #("id", json.string(session.id)),
            #(
              "bytes",
              json.int(
                session.bytes + result.unwrap(dict.get(totals, session.id), 0),
              ),
            ),
          ])
        }),
      ),
      #("images", json.int(images.bytes)),
      #("free_pages", json.int(pages.free_pages)),
      #("page_size", json.int(pages.page_size)),
    ]),
  )
}

pub fn vacuum(path: String) -> Result(Nil, String) {
  with_database(path, "rw", storage_cli_sql.vacuum)
}

/// The caller owns the home lock for this whole handshake. Effect callbacks
/// let lifetime tests pause actual work without production environment hooks.
pub fn maintain(
  home: String,
  claim_home: fn(String) -> Result(Nil, sqlight.Error),
  remove_file: fn(String) -> Result(Nil, String),
  vacuum_database: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  use _ <- result.try(
    claim_home(home)
    |> result.map_error(fn(error) {
      case error.code {
        sqlight.Busy | sqlight.Locked ->
          "storage is in use by an Albedo daemon or maintenance command; stop Albedo after its work finishes, or wait for maintenance, then try again; no files have been removed"
        _ ->
          case error.message {
            "" -> "could not claim storage: " <> home
            message -> message
          }
      }
    }),
  )
  use line <- result.try(read_line())
  use paths <- result.try(case line {
    None -> Error("missing maintenance candidates")
    Some(line) ->
      json.parse(line, {
        use paths <- decode.field("paths", decode.list(decode.string))
        decode.success(paths)
      })
      |> result.replace_error("invalid maintenance candidates")
  })
  use captured <- result.try(list.try_map(paths, required_identity))
  io.println("{\"ready\":true}")
  use line <- result.try(read_line())
  case line {
    None -> Ok(Nil)
    Some(line) -> {
      use work <- result.try(
        json.parse(line, {
          use apply <- decode.field("apply", decode.bool)
          use vacuum <- decode.field("vacuum", decode.bool)
          use before <- decode.field("before", decode.int)
          use free_pages <- decode.field("free_pages", decode.int)
          decode.success(Authorization(apply, vacuum, before, free_pages))
        })
        |> result.replace_error("invalid maintenance authorization"),
      )
      case work.apply {
        False -> Ok(Nil)
        True ->
          apply_maintenance(
            home,
            paths,
            captured,
            work,
            remove_file,
            vacuum_database,
          )
      }
    }
  }
}

fn apply_maintenance(
  home: String,
  paths: List(String),
  captured: List(FileIdentity),
  work: Authorization,
  remove_file: fn(String) -> Result(Nil, String),
  vacuum_database: fn(String) -> Result(Nil, String),
) -> Result(Nil, String) {
  watch_owner()
  use _ <- result.try(
    list.zip(paths, captured)
    |> list.try_each(fn(entry) {
      let #(path, approved) = entry
      use fresh <- result.try(required_identity(path))
      case fresh == approved {
        True -> Ok(Nil)
        False ->
          Error("file changed after the preview; cleanup stopped: " <> path)
      }
    }),
  )
  use _ <- result.try(list.try_each(paths, remove_file))
  use report <- result.try(shrink(home, work, vacuum_database))
  io.println(json.to_string(json.object([#("result", report)])))
  Ok(Nil)
}

fn shrink(
  home: String,
  work: Authorization,
  vacuum_database: fn(String) -> Result(Nil, String),
) -> Result(json.Json, String) {
  let path = home <> "/albedo.sqlite"
  use after <- result.try(case work.vacuum {
    False -> Ok(0)
    True if work.before == 0 -> Error("no SQLite database to shrink")
    True if work.free_pages == 0 -> Ok(0)
    True -> {
      use _ <- result.try(vacuum_database(path))
      use found <- result.try(required_identity(path))
      Ok(bytes(found))
    }
  })
  let vacuumed = work.vacuum && work.free_pages != 0
  Ok(
    json.object([
      #("VacuumSkipped", json.bool(work.vacuum && work.free_pages == 0)),
      #("Vacuumed", json.bool(vacuumed)),
      #(
        "Before",
        json.int(case vacuumed {
          True -> work.before
          False -> 0
        }),
      ),
      #("After", json.int(after)),
    ]),
  )
}

fn worktrees(home: String, apply: Bool) -> Result(Nil, String) {
  let cutoff = albedo_clock.system_seconds() - 3600
  let candidates = fn(target) {
    with_database(home <> "/albedo.sqlite", "ro", worktree_sql.cache_candidates(
      db: _,
      target: target,
      cutoff: cutoff * 1000,
    ))
  }
  use reports <- result.map(artifacts.collect(
    home,
    candidates,
    fn(_) { True },
    apply,
    cutoff,
  ))
  let verb = case apply {
    True -> "removed"
    False -> "eligible"
  }
  case reports {
    [] -> io.println("No eligible agent worktrees.")
    _ ->
      list.each(reports, fn(report) {
        io.println(
          report.id
          <> "  "
          <> int.to_string(report.bytes)
          <> " bytes in "
          <> int.to_string(report.directories)
          <> " directories "
          <> verb,
        )
      })
  }
}
