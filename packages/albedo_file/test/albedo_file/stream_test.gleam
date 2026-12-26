//// A streamed file is new and private, and its hash is the hash of its
//// bytes. A stored zip holds exactly the files it was given.

import albedo_file
import albedo_file/info
import albedo_file/stream
import albedo_file/zip
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/list
import gleam/result

pub fn a_streamed_file_is_new_private_and_hashes_right_test() -> Nil {
  use home <- scratch("stream")
  let path = home <> "/file"
  let assert Ok(writer) = stream.create(path)
  assert stream.write(writer, <<"one ":utf8>>) == Ok(Nil)
  assert stream.write(writer, <<"two":utf8>>) == Ok(Nil)
  assert stream.sync(writer) == Ok(Nil)
  stream.close(writer)
  assert albedo_file.read(path) == Ok(<<"one two":utf8>>)
  assert stream.size(path) == Ok(7)
  assert stream.sha256(path)
    == Ok("8ab63e29a4ba14e4e1688f9c15e5af90895421358c945b0431f85d66977bd3d2")
  let assert Ok(file) = info.read(path)
  assert file.mode % 512 == 0o600
  assert result.is_error(stream.create(path))
}

pub fn a_missing_file_has_no_size_or_hash_test() -> Nil {
  use home <- scratch("missing")
  assert stream.size(home) == Error(Nil)
  assert stream.sha256(home <> "/none") == Error(Nil)
}

pub fn a_stored_zip_opens_with_the_same_files_test() -> Nil {
  use home <- scratch("zip")
  let files = [#("trace.jsonl", <<"{}\n":utf8>>), #("empty.json", <<>>)]
  let entries = {
    use #(name, bytes) <- list.map(files)
    let assert Ok(Nil) = albedo_file.write_private(home <> "/" <> name, bytes)
    zip.Entry(name:, source: home <> "/" <> name)
  }
  assert zip.store(home <> "/out.zip", entries) == Ok(Nil)
  let assert Ok(unpacked) =
    unzip(charlist.from_string(home <> "/out.zip"), [Memory])
  assert list.map(unpacked, fn(file) { #(charlist.to_string(file.0), file.1) })
    == files
}

pub fn a_name_that_leaves_the_folder_is_refused_test() -> Nil {
  use home <- scratch("names")
  let assert Ok(Nil) = albedo_file.write_private(home <> "/a", <<>>)
  use name <- list.each(["", "..", "a/b", "é"])
  assert zip.store(home <> "/out.zip", [zip.Entry(name:, source: home <> "/a")])
    == Error(zip.InvalidName(name))
}

type UnzipOption {
  Memory
}

@external(erlang, "zip", "unzip")
fn unzip(
  archive: Charlist,
  options: List(UnzipOption),
) -> Result(List(#(Charlist, BitArray)), Dynamic)

fn scratch(name: String, run: fn(String) -> Nil) -> Nil {
  let home = "/tmp/albedo-stream-test-" <> name
  let _ = albedo_file.delete_tree(home)
  let assert Ok(Nil) = albedo_file.make_directory(home)
  run(home)
  let _ = albedo_file.delete_tree(home)
  Nil
}
