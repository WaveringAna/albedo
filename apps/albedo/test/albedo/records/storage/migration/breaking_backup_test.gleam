//// Before a breaking migration this build declares and a home has not run,
//// startup copies the home whole, records the names with the copy, and
//// keeps the newest three finished copies (robot-docs/migrations.md,
//// "Backups"). A defect here loses the only copy of a home a migration
//// then rewrites, copies on every start, or lets copies pile up. Startup's
//// check runs on a plain home directory, so no daemon is needed: the test
//// unrecords one name this build declares, as the end-to-end test did.

import albedo/kernel/migrations/cell_images
import albedo/kernel/migrations/cell_packing
import albedo/records/storage/migrations
import albedo/session/registry
import albedo_sdk/migration
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/int
import gleam/list
import gleam/string
import sqlight

pub fn a_pending_breaking_migration_copies_the_home_once_test() -> Nil {
  let home =
    "/tmp/albedo-breaking-backup-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let backups = home <> "/backups"
  let _ = ensure_path(backups <> "/")
  let database = home <> "/albedo.sqlite"
  let declared =
    list.append(migrations.breaking(), [cell_images.name, cell_packing.name])
  let assert [pending, ..ran] = declared
  let assert Ok(db) = sqlight.open(database)
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT); INSERT INTO sessions VALUES('kept')",
      db,
    )
  list.each(ran, fn(name) {
    let assert Ok(_) = migration.record(db, name)
  })
  let assert Ok(_) = albedo_sqlite.close(db)
  // Copies older starts left, and a newer partial one a crash left.
  list.each(["1000000000001", "1000000000002", "1000000000003"], fn(stamp) {
    let _ =
      write_file(
        backups <> "/albedo-before-breaking-" <> stamp <> ".sqlite",
        <<>>,
      )
  })
  let unfinished =
    backups <> "/albedo-before-breaking-9999999999999.sqlite.partial"
  let _ = write_file(unfinished, <<>>)

  assert registry.check_storage(home, []) == Ok(registry.Ready)
  let made = copies(backups)
  assert list.take(made, 2)
    == [
      "albedo-before-breaking-1000000000002.sqlite",
      "albedo-before-breaking-1000000000003.sqlite",
    ]
  assert list.length(made) == 3
  assert !is_file(unfinished)
  let assert [_, _, newest] = made
  let copy = backups <> "/" <> newest
  assert mode(copy) == 0o600
  assert mode(backups) == 0o700
  // The copy is the home before the migration: its session, and a record
  // without the pending name, which the home itself now has.
  let assert Ok(copied) = sqlight.open(copy)
  let assert Ok([1]) =
    sqlight.query(
      "SELECT count(*) FROM sessions WHERE id='kept'",
      copied,
      [],
      decode.field(0, decode.int, decode.success),
    )
  let _ = albedo_sqlite.close(copied)
  let assert Ok(in_copy) = migration.recorded(copy)
  assert !list.contains(in_copy, pending)
  let assert Ok(in_home) = migration.recorded(database)
  assert list.contains(in_home, pending)

  // Recorded with the copy, so the next start copies nothing.
  assert registry.check_storage(home, []) == Ok(registry.Ready)
  assert copies(backups) == made
  let _ = del_dir_r(home)
  Nil
}

fn copies(backups: String) -> List(String) {
  let assert Ok(names) = list_dir(backups)
  list.map(names, charlist.to_string)
  |> list.filter(fn(name) {
    string.starts_with(name, "albedo-before-breaking-")
    && string.ends_with(name, ".sqlite")
  })
  |> list.sort(string.compare)
}

fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

@external(erlang, "file", "list_dir")
fn list_dir(path: String) -> Result(List(charlist.Charlist), Dynamic)

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "filelib", "ensure_path")
fn ensure_path(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int
