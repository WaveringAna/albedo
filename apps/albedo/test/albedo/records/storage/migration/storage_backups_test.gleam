//// Which migration backups the storage report offers to prune. Startup
//// writes `albedo-before-breaking-*` copies before breaking migrations and
//// the image-store upgrade wrote `albedo-before-image-store-*` ones; a report
//// that knows only one prefix hides the other's bytes from cleanup and from
//// the recent-backup count. The daemon's report reads files it can be
//// pointed at, so this needs no daemon.

import albedo/records/history/conversation
import albedo/records/storage/accounting/storage_report
import albedo/runtime
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/int
import gleam/list
import gleam/string

pub fn breaking_and_image_store_backups_are_both_reported_test() -> Nil {
  let home =
    "/tmp/albedo-storage-backups-"
    <> charlist.to_string(os_getpid())
    <> "-"
    <> int.to_string(unique_integer([atom.create("positive")]))
  let backups = home <> "/backups/"
  let _ = make_dir_all(backups)
  let old = [
    "albedo-before-breaking-1.sqlite",
    "albedo-before-image-store-1.sqlite",
  ]
  let recent = [
    "albedo-before-breaking-2.sqlite",
    "albedo-before-image-store-2.sqlite",
  ]
  // Neither a crash's partial copy nor someone else's file is a backup.
  let other = ["albedo-before-breaking-3.sqlite.partial", "personal.sqlite"]
  list.each(list.flatten([old, recent, other]), fn(name) {
    let _ = write_file(backups <> name, <<"data">>)
    Nil
  })
  list.each(list.append(old, other), fn(name) {
    let _ = change_time(backups <> name, #(#(2000, 1, 1), #(0, 0, 0)))
    Nil
  })
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(report) = storage_report.observe(ledger, home)
  let files = report.files
  assert list.map(files.items, fn(file) {
      string.replace(file.path, backups, "")
    })
    == old
  assert files.totals.recent_backup_count == 2
  assert files.totals.recent_backup_bytes == 8
  assert files.totals.backup_bytes == 24
  let _ = delete_tree(home)
  Nil
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "filelib", "ensure_path")
fn make_dir_all(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "change_time")
fn change_time(
  path: String,
  time: #(#(Int, Int, Int), #(Int, Int, Int)),
) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic

@external(erlang, "os", "getpid")
fn os_getpid() -> charlist.Charlist
