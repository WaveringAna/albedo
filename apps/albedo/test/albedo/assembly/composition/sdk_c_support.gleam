//// Fixtures shared by the extension SDK tests: a fresh VM per time zone, a
//// scratch home, file modes, and the cache and header cases that need
//// files or values a typed caller cannot make.

import albedo/support/fresh_vm
import albedo_ext_bedrock/profiles
import albedo_ext_codex/catalog
import albedo_ext_webhooks/ledger
import albedo_file
import albedo_file/info as file_info
import albedo_protect
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/string

@external(erlang, "file", "make_symlink")
fn make_symlink(existing: String, new: String) -> Dynamic

@external(erlang, "file", "read_link")
fn read_link(path: String) -> Result(Charlist, Dynamic)

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

/// A value of any type where the callee's type says otherwise, as an
/// untyped caller could pass it.
@external(erlang, "gleam@function", "identity")
fn coerce(value: a) -> b

/// Runs `stamp_zones_test.<function>` in a fresh VM under time zone
/// `zone`: libc caches TZ, so each zone needs its own VM.
pub fn zone(zone: String, function: String) -> Nil {
  fresh_vm.run(
    "'albedo@assembly@composition@resources@stamp_zones_test':"
      <> function
      <> "()",
    [
      #("TZ", zone),
    ],
  )
}

/// Runs `run` with a fresh directory, removed afterwards.
pub fn home(run: fn(String) -> Nil) -> Nil {
  let path = "/tmp/albedo-sdk-c-" <> int.to_string(int.random(1_000_000_000))
  let _ = make_dir(path)
  albedo_protect.finally(fn() { run(path) }, fn() { delete_tree(path) })
}

/// The permission bits of `path`.
pub fn mode(path: String) -> Int {
  let assert Ok(info) = file_info.read(path)
  int.bitwise_and(info.mode, 0o777)
}

/// A symlink loop makes reading fail even as root. Renaming a new cache over
/// the symlink would still succeed, so a failed read must prevent the write.
pub fn unreadable_cache(home: String) -> Nil {
  let path = home <> "/bedrock-inference-profiles.json"
  let _ = make_symlink(path, path)
  profiles.save(home, "new", "model")
  let assert Ok(target) = read_link(path)
  assert charlist.to_string(target) == path
}

/// Headers an untyped caller can pass where a text is expected.
pub fn webhook_headers() -> Nil {
  list.each(
    [coerce(Nil), coerce([]), coerce(dynamic.properties([])), coerce(12)],
    fn(header) {
      assert !ledger.verify(<<>>, header, "", "")
    },
  )
}

/// The models cache written where an older release, reading the home as
/// Latin-1, put it, is found at the home's real path.
pub fn codex_legacy(home: String) -> Nil {
  let canonical = home <> "/é"
  // Each byte of the UTF-8 path read as its own character.
  let legacy =
    bit_array.from_string(canonical)
    |> bytes
    |> list.filter_map(string.utf_codepoint)
    |> string.from_utf_codepoints
  let name = "codex-models.json"
  let saved = <<"{\"clientVersion\":\"fixture\",\"accounts\":{}}">>
  albedo_file.ensure_parent(legacy <> "/" <> name)
  let assert Ok(Nil) = albedo_file.write_private(legacy <> "/" <> name, saved)
  assert catalog.listed(canonical, []) == []
  assert albedo_file.read(canonical <> "/" <> name) == Ok(saved)
}

fn bytes(data: BitArray) -> List(Int) {
  case data {
    <<byte, rest:bytes>> -> [byte, ..bytes(rest)]
    _ -> []
  }
}
