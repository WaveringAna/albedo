//// A Python kernel can hold a file open while concurrent input admissions
//// publish the same path. HTTP E2E cannot pause that OS reader
//// deterministically; this descriptor invariant catches in-place truncation
//// without a timing race.

import albedo/records/attachments/pastes
import albedo_file
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/int

type Mode {
  Read
  Binary
  Raw
}

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(Dynamic, Dynamic)

@external(erlang, "file", "read")
fn read(device: Dynamic, size: Int) -> Result(BitArray, Dynamic)

@external(erlang, "file", "close")
fn close(device: Dynamic) -> Atom

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic

pub fn replacement_keeps_open_readers_on_complete_snapshot_test() -> Nil {
  let dir =
    "/tmp/albedo-attachment-storage-"
    <> int.to_string(int.random(1_000_000_000))
  let path = dir <> "/attachment.txt"
  let assert Ok(Nil) = pastes.save(path, <<"original bytes">>)
  let assert Ok(reader) = open(path, [Read, Binary, Raw])
  let replaced = pastes.save(path, <<"replacement bytes">>)
  let published = albedo_file.read(path)
  let kept = read(reader, 64)
  let _ = close(reader)
  let _ = delete_tree(dir)
  assert replaced == Ok(Nil)
  assert published == Ok(<<"replacement bytes">>)
  assert kept == Ok(<<"original bytes">>)
}
