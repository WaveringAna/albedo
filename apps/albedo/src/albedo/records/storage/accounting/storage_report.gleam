//// Read-only storage accounting. SQL stays on the store owner; filesystem
//// inspection runs in the HTTP request process after the projection returns.

import albedo/generated/sql/records/storage/accounting/storage_report_sql
import albedo/generated/sql/records/storage/sessions/session_bytes_sql
import albedo/platform/host/disk
import albedo/records/storage/sessions/session_bytes
import albedo_bytes/scalars
import albedo_clock
import albedo_sdk/store
import albedo_sqlite
import albedo_sqlite/generated/sql/schema_sql
import albedo_wire/storage as wire
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sqlight

/// The database half of the report.
pub type Database {
  Database(
    sessions: wire.StorageSessionPage,
    images: wire.StorageReportImages,
    pages: PageTotals,
  )
}

/// The filesystem half: the database's own files, then the page of files a
/// cleanup may remove, with the totals of every kind.
type Filesystem {
  Filesystem(database: Int, wal: Int, files: wire.StorageFilePage)
}

/// Filesystem accounting only. This never opens SQLite or follows storage
/// symlinks.
fn inspect(home: String, sessions: List(String)) -> Result(Filesystem, String) {
  use _ <- result.try(directory(home))
  let database = disk.join(home, "albedo.sqlite")
  use database_bytes <- result.try(regular_size(database))
  use wal <- result.try(regular_size(database <> "-wal"))
  use shm <- result.try(regular_size(database <> "-shm"))
  // Native mtimes have second precision. Strict comparison conservatively
  // delays eligibility by less than a second instead of marking a newer file
  // old.
  let cutoff = albedo_clock.system_seconds() - 30 * 24 * 60 * 60
  let known = set.from_list(sessions)
  use kernels <- result.try(storage_files(
    disk.join(home, "kernels"),
    Kernel,
    known,
    cutoff,
  ))
  use backups <- result.try(storage_files(
    disk.join(home, "backups"),
    Backup,
    known,
    cutoff,
  ))
  use shell_output <- result.try(shell_output(disk.join(home, "shell-output")))
  use names <- result.try(sorted_names(home))
  let excluded = [
    "kernels", "backups", "albedo.sqlite", "albedo.sqlite-wal",
    "albedo.sqlite-shm",
  ]
  use other <- result.try(
    list.try_fold(names, 0, fn(total, name) {
      case list.contains(excluded, name) {
        True -> Ok(total)
        False ->
          size_if_regular(disk.join(home, name))
          |> result.map(fn(size) { total + size })
      }
    }),
  )
  Ok(Filesystem(
    database: database_bytes,
    wal: wal + shm,
    files: wire.StorageFilePage(
      items: list.append(kernels.old, backups.old),
      next: None,
      totals: wire.StorageFilePageTotals(
        kernel_bytes: kernels.total,
        backup_bytes: backups.total,
        other_bytes: other,
        shell_output_bytes: shell_output,
        recent_backup_bytes: backups.recent_bytes,
        recent_backup_count: backups.recent_count,
      ),
    ),
  ))
}

type StorageKind {
  Kernel
  Backup
}

type StorageFiles {
  StorageFiles(
    total: Int,
    old: List(wire.StorageFile),
    recent_bytes: Int,
    recent_count: Int,
  )
}

/// The regular files in `dir`: their bytes, the eligible ones last written
/// before `cutoff`, and the bytes and count of recent eligible backups.
fn storage_files(
  dir: String,
  kind: StorageKind,
  known: set.Set(String),
  cutoff: Int,
) -> Result(StorageFiles, String) {
  use present <- result.try(directory(dir))
  use <- bool.guard(!present, Ok(StorageFiles(0, [], 0, 0)))
  use names <- result.try(sorted_names(dir))
  use files <- result.map(
    list.try_fold(names, StorageFiles(0, [], 0, 0), fn(files, name) {
      let path = disk.join(dir, name)
      use info <- result.try(entry_info(path))
      case info.kind {
        disk.Regular -> {
          let size = info.size
          let total = files.total + size
          Ok(
            case
              eligible(kind, name, known),
              info.modified_seconds < cutoff,
              kind
            {
              True, True, _ ->
                StorageFiles(..files, total:, old: [
                  cleanup_candidate(kind, path, size),
                  ..files.old
                ])
              True, False, Backup ->
                StorageFiles(
                  total:,
                  old: files.old,
                  recent_bytes: files.recent_bytes + size,
                  recent_count: files.recent_count + 1,
                )
              _, _, _ -> StorageFiles(..files, total:)
            },
          )
        }
        disk.Directory if kind == Kernel -> {
          use <- bool.guard(
            !string.ends_with(name, ".state.originals"),
            Ok(files),
          )
          use bytes <- result.map(originals_bytes(path))
          StorageFiles(..files, total: files.total + bytes)
        }
        _ -> Ok(files)
      }
    }),
  )
  StorageFiles(..files, old: list.reverse(files.old))
}

fn cleanup_candidate(
  kind: StorageKind,
  path: String,
  bytes: Int,
) -> wire.StorageFile {
  let #(category, reason) = case kind {
    Kernel -> #(wire.StorageFileCategoryKernel, "old_kernel")
    Backup -> #(wire.StorageFileCategoryBackup, "old_backup")
  }
  wire.StorageFile(
    path:,
    category:,
    bytes:,
    modified_at: None,
    cleanup_candidate: True,
    cleanup_reason: Some(reason),
  )
}

fn originals_bytes(path: String) -> Result(Int, String) {
  use entries <- result.try(sorted_names(path))
  entries
  |> list.filter(string.ends_with(_, ".state"))
  |> list.try_fold(0, fn(total, entry) {
    size_if_regular(disk.join(path, entry))
    |> result.map(fn(size) { total + size })
  })
}

fn eligible(kind: StorageKind, name: String, known: set.Set(String)) -> Bool {
  case kind {
    Kernel ->
      string.ends_with(name, ".state")
      && !set.contains(known, scalars.take(name, scalars.length(name) - 6))
    // Copies taken before breaking migrations (session/registry) and before
    // the image-store upgrade. A `.partial` copy is startup's to remove.
    Backup ->
      {
        string.starts_with(name, "albedo-before-breaking-")
        || string.starts_with(name, "albedo-before-image-store-")
      }
      && string.ends_with(name, ".sqlite")
  }
}

/// Shell captures, `<session>/<command>` files. A fork's capture is a second
/// name for its source's file, so each file counts once.
fn shell_output(dir: String) -> Result(Int, String) {
  use present <- result.try(directory(dir))
  use <- bool.guard(!present, Ok(0))
  use sessions <- result.try(sorted_names(dir))
  use files <- result.map(
    list.try_fold(sessions, dict.new(), fn(files, session) {
      let folder = disk.join(dir, session)
      use present <- result.try(directory(folder))
      use <- bool.guard(!present, Ok(files))
      use names <- result.try(sorted_names(folder))
      list.try_fold(names, files, fn(files, name) {
        use info <- result.map(entry_info(disk.join(folder, name)))
        case info.kind {
          disk.Regular ->
            dict.insert(files, #(info.device, info.inode), info.size)
          _ -> files
        }
      })
    }),
  )
  dict.values(files) |> int.sum
}

/// Whether a directory is at `path`. A missing one is `False`, and anything
/// else is an error.
fn directory(path: String) -> Result(Bool, String) {
  use found <- result.try(storage_info(path))
  case found {
    None -> Ok(False)
    Some(disk.LinkInfo(kind: disk.Directory, ..)) -> Ok(True)
    Some(_) -> fail(path, "expected a directory for storage")
  }
}

fn regular_size(path: String) -> Result(Int, String) {
  use found <- result.try(storage_info(path))
  case found {
    None -> Ok(0)
    Some(disk.LinkInfo(kind: disk.Regular, size:, ..)) -> Ok(size)
    Some(_) -> fail(path, "expected a regular file for storage")
  }
}

fn size_if_regular(path: String) -> Result(Int, String) {
  use info <- result.map(entry_info(path))
  case info.kind {
    disk.Regular -> info.size
    _ -> 0
  }
}

/// A listed entry, which must still exist.
fn entry_info(path: String) -> Result(disk.LinkInfo, String) {
  use found <- result.try(storage_info(path))
  case found {
    Some(info) -> Ok(info)
    None -> fail(path, "entry disappeared during storage inspection")
  }
}

/// What `path` names itself, `None` when nothing is there.
fn storage_info(path: String) -> Result(Option(disk.LinkInfo), String) {
  case disk.link_info(path) {
    Ok(info) -> Ok(Some(info))
    Error("enoent") -> Ok(None)
    Error(reason) -> fail(path, reason)
  }
}

fn sorted_names(path: String) -> Result(List(String), String) {
  case disk.names(path) {
    Ok(names) -> Ok(list.sort(names, string.compare))
    Error(reason) -> fail(path, reason)
  }
}

/// `"<reason>: <path>"`.
fn fail(path: String, reason: String) -> Result(a, String) {
  Error(reason <> ": " <> path)
}

/// The whole report, with every session and file on one page. The caller cuts
/// the pages a client asked for.
pub fn observe(
  db: store.Store,
  home: String,
) -> Result(wire.StorageReport, String) {
  use Database(sessions:, images:, pages:) <- result.try(store.snapshot(
    db,
    projection,
  ))
  use found <- result.map(inspect(
    home,
    list.map(sessions.items, fn(session) { session.id }),
  ))
  wire.StorageReport(
    database: wire.StorageReportDatabase(
      main_file_bytes: found.database,
      wal_bytes: found.wal,
      page_size_bytes: pages.page_size,
      page_count: pages.page_count,
      free_page_count: pages.free_pages,
      used_bytes: { pages.page_count - pages.free_pages } * pages.page_size,
    ),
    sessions:,
    images:,
    files: found.files,
    measured_at: albedo_clock.format_rfc3339(albedo_clock.system_ms()),
  )
}

/// The database half of the report, read on `db` in one snapshot.
pub fn projection(db: sqlight.Connection) -> Result(Database, String) {
  use tables <- result.try(schema_sql.table_names(db:))
  use _ <- result.try(
    case
      list.contains(tables, "sessions") && list.contains(tables, "transcript")
    {
      True -> Ok(Nil)
      False ->
        Error("storage report requires the sessions and transcript tables")
    },
  )
  use totals <- result.try(session_bytes.totals(
    db,
    tables,
    session_bytes.Current,
  ))
  use rows <- result.try(session_bytes_sql.visible_sessions(db:))
  let sessions =
    list.map(rows, fn(row) {
      wire.StorageSession(
        id: row.id,
        title: row.title,
        workspace: row.workspace,
        created_at: option.map(row.created_at, albedo_clock.format_rfc3339),
        activity_at: option.map(row.activity_at, albedo_clock.format_rfc3339),
        estimated_content_bytes: dict.get(totals, row.id) |> result.unwrap(0),
      )
    })
  use #(images, pages) <- result.try(database_totals(
    db,
    list.contains(tables, "images"),
  ))
  Ok(Database(
    sessions: wire.StorageSessionPage(
      items: sessions,
      next: None,
      total_count: list.length(sessions),
      total_estimated_content_bytes: list.fold(sessions, 0, fn(sum, session) {
        sum + session.estimated_content_bytes
      }),
    ),
    images: wire.StorageReportImages(
      count: images.image_count,
      bytes: images.bytes,
    ),
    pages:,
  ))
}

/// Physical page and image accounting on the report's snapshot connection.
pub fn database_totals(
  db: sqlight.Connection,
  has_images: Bool,
) -> Result(#(storage_report_sql.ImageTotalsRow, PageTotals), String) {
  use images <- result.try(case has_images {
    False -> Ok(storage_report_sql.ImageTotalsRow(bytes: 0, image_count: 0))
    True ->
      storage_report_sql.image_totals(db:)
      |> albedo_sqlite.first(missing: "missing storage accounting value")
  })
  use pages <- result.map(page_totals(db))
  #(images, pages)
}

pub type PageTotals {
  PageTotals(free_pages: Int, page_size: Int, page_count: Int)
}

/// Physical page accounting on the caller's report snapshot.
fn page_totals(db: sqlight.Connection) -> Result(PageTotals, String) {
  let missing = "missing storage accounting value"
  use free_pages <- result.try(
    storage_report_sql.freelist_count(db:) |> albedo_sqlite.first(missing:),
  )
  use page_size <- result.try(
    storage_report_sql.page_size(db:) |> albedo_sqlite.first(missing:),
  )
  use page_count <- result.map(
    storage_report_sql.page_count(db:) |> albedo_sqlite.first(missing:),
  )
  PageTotals(free_pages:, page_size:, page_count:)
}
