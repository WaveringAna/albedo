//// Recognize flat compiler caches. Never recursively remove a build tree.
//// Unknown formats (including future compiler versions) stay in place.

import albedo_file
import albedo_file/info
import albedo_sdk/worktree as wt
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string

pub type Kind {
  Gleam
  Dependencies
  Incremental
}

pub opaque type Snapshot {
  Snapshot(entries: Dict(String, info.Info))
}

pub fn bytes(snapshot: Snapshot) -> Int {
  dict.fold(snapshot.entries, 0, fn(total, _, entry) { total + entry.size })
}

/// Read metadata before opening any file. A single link, special file,
/// nested directory, unreadable entry or recent write protects the unit.
pub fn inspect(
  dir: String,
  original: String,
  kind: Kind,
  device: Int,
  cutoff: Int,
) -> Result(Snapshot, Nil) {
  use names <- result.try(info.list_strict(dir) |> result.replace_error(Nil))
  use <- bool.guard(names == [], Error(Nil))
  use files <- result.try(
    list.try_map(names, fn(name) {
      use entry <- result.try(
        info.read_link(dir <> "/" <> name) |> result.replace_error(Nil),
      )
      use <- bool.guard(
        entry.kind != info.Regular
          || entry.major_device != device
          || entry.mtime > cutoff
          || string.starts_with(name, "."),
        Error(Nil),
      )
      Ok(#(name, entry))
    }),
  )
  let known = case kind {
    Gleam -> {
      let present = set.from_list(names)
      list.all(names, fn(name) { gleam_file(dir, name, present) })
    }
    Dependencies -> dependencies(dir, original, names)
    Incremental ->
      list.contains(names, "dep-graph.bin")
      && list.all(names, fn(name) { incremental_file(dir, name) })
  }
  use <- bool.guard(!known, Error(Nil))
  Ok(Snapshot(dict.from_list(files)))
}

/// Remove only the inspected files under the private name. Never unlink an
/// entry added during cleanup or descend into a replacement directory.
pub fn clear(dir: String, snapshot: Snapshot) -> Result(Nil, String) {
  use _ <- result.try(
    list.try_each(dict.to_list(snapshot.entries), fn(pair) {
      let #(name, expected) = pair
      let path = dir <> "/" <> name
      use <- bool.guard(
        info.read_link(path) != Ok(expected),
        Error("changed file " <> name),
      )
      albedo_file.remove(path) |> result.replace_error("cannot remove " <> name)
    }),
  )
  albedo_file.delete_directory(dir)
  |> result.replace_error("cannot remove cache directory")
}

// A Gleam module cache names its module in the binary header. Its metadata
// and external-term abstract forms belong to that exact module. FFI sources,
// headers and JavaScript copies are deliberately never candidates.
fn gleam_file(dir: String, name: String, present: Set(String)) -> Bool {
  let path = dir <> "/" <> name
  case string.split_once(name, ".") {
    Ok(#(stem, "cache")) -> {
      let module = string.replace(stem, "@", "/")
      let size = string.code_unit_size(module)
      size > 0
      && size < 128
      && set.contains(present, stem <> ".cache_meta")
      && albedo_file.read_prefix(path, size + 2) == Ok(<<size, module:utf8, 0>>)
    }
    Ok(#(stem, "cache_meta")) ->
      set.contains(present, stem <> ".cache")
      && albedo_file.read_prefix(path, 1) == Ok(<<2>>)
    Ok(#(stem, "abstr")) ->
      set.contains(present, stem <> ".cache")
      && albedo_file.read_prefix(path, 2) == Ok(<<131, 108>>)
    _ -> False
  }
}

// Require rustc's own list of targets in a hashed dep-info file. A matching
// extension or a binary beside an unrelated .d file is insufficient.
fn dependencies(dir: String, original: String, names: List(String)) -> Bool {
  let deps = list.filter(names, fn(name) { string.ends_with(name, ".d") })
  let targets =
    list.try_fold(deps, set.new(), fn(acc, name) {
      let stem = albedo_file.rootname_without(name, ".d")
      use <- bool.guard(!hashed(stem), Error(Nil))
      use text <- result.try(
        wt.read_regular(dir <> "/" <> name, 4_194_304)
        |> result.try(bit_array.to_string),
      )
      let prefix = original <> "/"
      use <- bool.guard(
        !string.starts_with(text, prefix <> name <> ": "),
        Error(Nil),
      )
      let outputs =
        string.split(text, "\n")
        |> list.filter_map(fn(line) {
          use #(target, _) <- result.try(string.split_once(line, ": "))
          use <- bool.guard(!string.starts_with(target, prefix), Error(Nil))
          let output = albedo_file.basename(target)
          use <- bool.guard(target != prefix <> output, Error(Nil))
          case
            output == name
            || output == stem
            || list.any(
              [".rlib", ".rmeta", ".so", ".dylib", ".dll", ".a", ".lib"],
              fn(ext) { output == "lib" <> stem <> ext },
            )
          {
            True -> Ok(output)
            False -> Error(Nil)
          }
        })
      Ok(list.fold(outputs, acc, set.insert))
    })
  case targets {
    Error(_) -> False
    Ok(known) ->
      list.all(names, fn(name) {
        { set.contains(known, name) && cargo_file(dir, name) }
        || case string.split_once(name, ".") {
          Ok(#(stem, _)) ->
            string.ends_with(name, ".rcgu.o")
            && set.contains(known, stem <> ".d")
            && object_file(dir <> "/" <> name)
          _ -> False
        }
      })
  }
}

fn cargo_file(dir: String, name: String) -> Bool {
  let path = dir <> "/" <> name
  case albedo_file.extension(name) {
    ".d" -> True
    ".rlib" | ".a" | ".lib" ->
      albedo_file.read_prefix(path, 8) == Ok(<<"!<arch>\n":utf8>>)
    ".rmeta" -> albedo_file.read_prefix(path, 4) == Ok(<<"rust":utf8>>)
    _ -> object_file(path)
  }
}

fn hashed(stem: String) -> Bool {
  case string.split(stem, "-") {
    [name, hash] if name != "" ->
      string.code_unit_size(hash) == 16
      && list.all(string.to_graphemes(hash), fn(digit) {
        string.contains("0123456789abcdef", digit)
      })
    _ -> False
  }
}

fn incremental_file(dir: String, name: String) -> Bool {
  let path = dir <> "/" <> name
  case name {
    "query-cache.bin" | "dep-graph.bin" | "work-products.bin" ->
      albedo_file.read_prefix(path, 4) == Ok(<<"RSIC":utf8>>)
    "metadata.rmeta" -> albedo_file.read_prefix(path, 4) == Ok(<<"rust":utf8>>)
    _ ->
      string.ends_with(name, ".o")
      && string.code_unit_size(name) == 27
      && object_file(path)
  }
}

fn object_file(path: String) -> Bool {
  case albedo_file.read_prefix(path, 4) {
    Ok(<<127, "ELF":utf8>>) | Ok(<<207, 250, 237, 254>>) -> True
    _ -> False
  }
}
