//// The sign-in records and the intent key are read from private files with
//// a bounded read through a checked descriptor: a file past its bound is
//// refused without being read whole, and one that is not a private regular
//// file is refused before it is opened.

import albedo_bytes/ids
import albedo_file
import albedo_protect
import albedo_sdk/oauth_flows
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option.{None, Some}

type Stored {
  Absent
  Private(bytes: BitArray)
  /// A private file of one TiB, holding one byte at its end.
  Sparse
  Shared(bytes: BitArray)
  Linked
}

pub fn private_files_are_read_within_their_bound_test() -> Nil {
  let key = <<0:size(256)>>
  let cases = [
    #(Absent, Ok(None)),
    #(Private(key), Ok(Some(key))),
    #(Private(<<key:bits, 1>>), Error(albedo_file.TooLarge)),
    #(Sparse, Error(albedo_file.TooLarge)),
    #(Shared(key), Error(albedo_file.NotRegular)),
    #(Linked, Error(albedo_file.NotRegular)),
  ]
  use #(stored, expected) <- list.each(cases)
  let home = "/tmp/albedo-oauth-files-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(home)
  use <- albedo_protect.finally(after: fn() {
    let _ = albedo_file.delete_tree(home)
    Nil
  })
  let path = home <> "/.oauth-intent-key"
  case stored {
    Absent -> Nil
    Private(bytes) -> write(path, bytes, 0o600)
    Shared(bytes) -> write(path, bytes, 0o644)
    Sparse -> {
      write(path, <<>>, 0o600)
      let assert Ok(file) = open(path, [Write, Raw])
      assert pwrite(file, 1_099_511_627_776, <<1>>) == ok()
      assert close(file) == ok()
    }
    Linked -> {
      write(home <> "/target", key, 0o600)
      assert make_symlink(home <> "/target", path) == ok()
    }
  }
  assert oauth_flows.private_bytes(home, ".oauth-intent-key", 32) == expected
}

fn write(path: String, bytes: BitArray, mode: Int) -> Nil {
  let assert Ok(Nil) = albedo_file.write(path, bytes)
  assert change_mode(path, mode) == ok()
}

type Mode {
  Write
  Raw
}

type Device

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "make_symlink")
fn make_symlink(existing: String, new: String) -> Dynamic

@external(erlang, "file", "open")
fn open(path: String, modes: List(Mode)) -> Result(Device, Dynamic)

@external(erlang, "file", "pwrite")
fn pwrite(file: Device, at: Int, bytes: BitArray) -> Dynamic

@external(erlang, "file", "close")
fn close(file: Device) -> Dynamic
