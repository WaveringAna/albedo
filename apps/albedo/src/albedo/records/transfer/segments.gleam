//// Adapter declarations determine which segments a source exports and how
//// a target shifts row numbers. The caller owns the export snapshot and the
//// transaction that records the reserved offsets in the import receipt.

import albedo/generated/sql/records/transfer/transfers_sql
import albedo/kernel/cell_storage
import albedo/records/transfer/codec
import albedo/records/transfer/transfer_files
import albedo_protect
import albedo_sdk/store
import albedo_sdk/transfer.{type Adapter, type Segment}
import albedo_sqlite
import albedo_sqlite/identifier
import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import sqlight

/// Rows precede files in both the directory and the manifest.
pub fn export(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
  dir: String,
) -> Result(#(List(Segment), List(Segment)), String) {
  use images <- result.try(images(db, adapters, scope))
  use rows <- result.try(export_rows(db, adapters, scope, images, dir))
  use files <- result.try(export_files(adapters, scope, dir, list.length(rows)))
  Ok(#(rows, files))
}

/// The image hashes every owner's rows name, for `transfer_images(hash)`,
/// with those the moved sessions' kernel cells name. Core owns the kernel
/// journal and its connection-taking reads, so it collects the cells'
/// hashes itself rather than the adapter that carries their rows.
fn images(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
) -> Result(List(String), String) {
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.images(db, scope)
      |> result.map_error(fn(reason) { adapter.name <> " images: " <> reason })
    }),
  )
  use cells <- result.try(
    cell_storage.export_image_hashes(db, scope.sessions)
    |> result.map_error(fn(reason) { "kernel cell images: " <> reason }),
  )
  Ok(list.unique(list.flatten([cells, ..owned])))
}

/// Every owner's tables, owners in order and each owner's tables as declared.
fn export_rows(
  db: sqlight.Connection,
  adapters: List(Adapter),
  scope: transfer.Scope,
  images: List(String),
  dir: String,
) -> Result(List(Segment), String) {
  adapters
  |> list.flat_map(fn(adapter) {
    list.map(adapter.tables, fn(table) { #(adapter, table) })
  })
  |> list.index_map(fn(item, index) { #(index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(adapter, table)) = indexed
    let owner = adapter.name
    let of_table = fn(entries: List(#(String, String))) {
      list.filter_map(entries, fn(entry) {
        case entry.0 == table.name {
          True -> Ok(entry.1)
          False -> Error(Nil)
        }
      })
    }
    let path = dir <> "/" <> int.to_string(index) <> ".seg"
    albedo_protect.guarded(fn() {
      use segment <- result.try(codec.export_redacted(
        table,
        owner,
        db,
        scope.sessions,
        scope.workspace,
        images,
        path,
        unbounded,
        of_table(adapter.redacted),
        of_table(adapter.disabled),
      ))
      transfer_files.private(path) |> result.replace(segment)
    })
    |> result.map_error(fn(reason) {
      owner <> "/" <> table.name <> ": " <> reason
    })
  })
}

const unbounded = 9_223_372_036_854_775_807

fn export_files(
  adapters: List(Adapter),
  scope: transfer.Scope,
  dir: String,
  first: Int,
) -> Result(List(Segment), String) {
  use owned <- result.try(
    list.try_map(adapters, fn(adapter) {
      adapter.files(scope)
      |> result.map(list.map(_, fn(file) { #(adapter.name, file) }))
      |> result.map_error(fn(reason) { adapter.name <> " files: " <> reason })
    }),
  )
  owned
  |> list.flatten
  |> list.index_map(fn(item, index) { #(first + index, item) })
  |> list.try_map(fn(indexed) {
    let #(index, #(owner, file)) = indexed
    let target = dir <> "/" <> int.to_string(index) <> ".seg"
    let #(name, written) = case file {
      transfer.OnDisk(name, path) -> #(
        name,
        transfer_files.copy_file(path, target, unbounded),
      )
      transfer.Contents(name, bytes) -> #(
        name,
        transfer_files.write_file(target, bytes),
      )
    }
    case written {
      Ok(#(bytes, digest)) ->
        Ok(transfer.Segment(owner, name, 0, [], 0, bytes, digest))
      Error(reason) -> Error(owner <> "/" <> name <> ": " <> reason)
    }
  })
}

pub type SurveyFailure {
  Unsupported(String)
  Collision(String)
  ImportFailed(String)
  Storage(String)
}

pub opaque type Reservation {
  Reservation(sequence: transfer.Sequence, sql: List(String), top: Int)
}

/// Each staged row segment has its original path, even when the manifest
/// interleaves rows with files. Check all segments before reserving numbers.
pub fn survey(
  ledger: store.Store,
  adapters: List(Adapter),
  rows: List(#(String, Segment)),
  source: String,
  destination: String,
) -> Result(List(Reservation), SurveyFailure) {
  let sequences =
    adapters
    |> list.flat_map(fn(adapter) { adapter.shifts })
    |> list.map(fn(shift) { shift.sequence })
    |> list.unique
  use #(highest, tables) <- result.try(
    store.snapshot(ledger, fn(db) {
      use maxima <- result.try(
        list.try_map(rows, fn(row) {
          survey_segment(db, adapters, row.0, row.1, source, destination)
        }),
      )
      use tables <- result.try(
        list.try_map(sequences, fn(sequence) {
          transfers_sql.prepare(db: db, name: sequence_table(sequence))
          |> result.map(fn(sql) { #(sequence, sql) })
          |> result.map_error(Storage)
        }),
      )
      Ok(#(list.flatten(maxima), tables))
    }),
  )
  let reserved =
    list.map(tables, fn(table) {
      let #(sequence, sql) = table
      let top =
        highest
        |> list.filter(fn(seen) { seen.0 == sequence })
        |> list.fold(0, fn(top, seen) { int.max(top, seen.1) })
      Reservation(sequence, sql, top)
    })
  use _ <- result.try(list.try_each(reserved, validate_reservation))
  Ok(reserved)
}

fn validate_reservation(item: Reservation) -> Result(Nil, SurveyFailure) {
  case item {
    Reservation(sequence, [sql], top) if top > 0 ->
      case string.contains(string.uppercase(sql), "AUTOINCREMENT") {
        True -> Ok(Nil)
        False ->
          Error(Unsupported(
            sequence_table(sequence)
            <> " numbers rows without AUTOINCREMENT, so imported numbers cannot be reserved",
          ))
      }
    _ -> Ok(Nil)
  }
}

/// Reserve all surveyed numbers in the transaction that saves the offsets.
pub fn reserve(
  db: sqlight.Connection,
  reservations: List(Reservation),
) -> Result(List(#(String, Int)), String) {
  use item <- list.try_map(reservations)
  case item.sql {
    [] -> Ok(#(sequence_key(item.sequence), 0))
    _ -> reserve_sequence(db, item.sequence, item.top)
  }
}

/// One segment's survey: the highest number of each sequence it holds.
fn survey_segment(
  db: sqlight.Connection,
  adapters: List(Adapter),
  path: String,
  segment: Segment,
  source: String,
  destination: String,
) -> Result(List(#(transfer.Sequence, Int)), SurveyFailure) {
  let named = segment.owner <> "/" <> segment.name
  use adapter <- result.try(
    owner(adapters, segment.owner)
    |> result.map_error(ImportFailed),
  )
  use #(maxima, held) <- result.try(
    codec.survey(
      db,
      path,
      segment,
      changes_for(adapter, segment.name, fn(_) { 0 }, source, destination),
      !list.contains(adapter.shared, segment.name),
    )
    |> result.map_error(fn(reason) { ImportFailed(named <> ": " <> reason) }),
  )
  use <- bool.guard(
    held,
    Error(Collision(
      named
      <> " here already holds a row with the same key as one the move brings; nothing was imported",
    )),
  )
  Ok(
    list.filter_map(maxima, fn(seen) {
      list.find(adapter.shifts, fn(shift) {
        shift.table == segment.name && shift.column == seen.0
      })
      |> result.map(fn(shift) { #(shift.sequence, seen.1) })
    }),
  )
}

/// The offset for `sequence`: the highest number its table has used. Raises
/// the table's AUTOINCREMENT counter past `top` imported numbers.
fn reserve_sequence(
  db: sqlight.Connection,
  sequence: transfer.Sequence,
  top: Int,
) -> Result(#(String, Int), String) {
  let table_name = sequence_table(sequence)
  use table <- result.try(identifier.parse(table_name))
  use offset <- result.try(
    transfers_sql.sequence_offset(db:, table:, table_name:)
    |> albedo_sqlite.first(missing: "sequence unavailable"),
  )
  let through = offset + top
  // Check the signed range before either statement can change the counter.
  use <- bool.guard(
    through < -unbounded - 1 || through > unbounded,
    Error("transfer sequence exceeds SQLite's signed integer range"),
  )
  use _ <- result.try(transfers_sql.raise_sequence(
    db:,
    table_name:,
    seq: through,
  ))
  use _ <- result.try(transfers_sql.create_sequence(
    db:,
    table_name:,
    seq: through,
  ))
  Ok(#(sequence_key(sequence), offset))
}

/// The adapter defines the cell changes and whether to keep matching rows.
pub fn plan(
  adapters: List(Adapter),
  segment: Segment,
  offset: fn(transfer.Sequence) -> Int,
  source: String,
  destination: String,
) -> Result(#(codec.Changes, Bool), String) {
  use adapter <- result.try(owner(adapters, segment.owner))
  Ok(#(
    changes_for(adapter, segment.name, offset, source, destination),
    list.contains(adapter.shared, segment.name),
  ))
}

fn owner(adapters: List(Adapter), name: String) -> Result(Adapter, String) {
  list.find(adapters, fn(adapter) { adapter.name == name })
  |> result.replace_error("this daemon has no extension " <> name)
}

/// What `adapter` declares for `table`'s cells, with each sequence's offset.
fn changes_for(
  adapter: Adapter,
  table: String,
  offset: fn(transfer.Sequence) -> Int,
  source: String,
  destination: String,
) -> codec.Changes {
  codec.Changes(
    list.filter_map(adapter.shifts, fn(shift) {
      case shift.table == table {
        True -> Ok(#(shift.column, offset(shift.sequence)))
        False -> Error(Nil)
      }
    }),
    list.filter_map(adapter.rewrites, fn(rewrite) {
      case rewrite.table == table {
        True -> Ok(#(rewrite.column, rewrite.rewrite(_, offset)))
        False -> Error(Nil)
      }
    }),
    list.filter_map(adapter.workspaces, fn(cell) {
      case cell.0 == table {
        True -> Ok(cell.1)
        False -> Error(Nil)
      }
    }),
    source,
    destination,
  )
}

pub fn offset(offsets: List(#(String, Int))) -> fn(transfer.Sequence) -> Int {
  fn(sequence) {
    list.key_find(offsets, sequence_key(sequence)) |> result.unwrap(0)
  }
}

fn sequence_table(sequence: transfer.Sequence) -> String {
  case sequence {
    transfer.Transcript -> "transcript"
    transfer.RowId(table) -> table
  }
}

fn sequence_key(sequence: transfer.Sequence) -> String {
  case sequence {
    transfer.Transcript -> "transcript"
    transfer.RowId(table) -> "rowid:" <> table
  }
}
