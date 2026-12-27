//// The content digest of this daemon's own build: SHA-256 over the sorted
//// relative paths and bytes of every regular file under every runtime app's
//// `ebin/` and `priv/` trees, symlinks followed, or the builder's sealed
//// sidecar. The CLI hashes its candidate build with the same recipe
//// (cli/internal/entrypoint/build_identity.go). The shared fixture in
//// apps/albedo/test/fixtures/build-digest pins the two implementations together.

import albedo/assembly/composition/extension_cache
import albedo/assembly/composition/extensions
import albedo_bytes/digest
import albedo_bytes/text
import albedo_env/log
import albedo_file
import albedo_file/info as file_info
import albedo_process/pinned
import gleam/bit_array
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

const seal_name = ".build-digest-v2"

/// Capture once for the VM's life, before code-cache relocation. Even an
/// unreadable build stays unknown rather than acquiring a later tree's identity.
pub fn build_digest() -> String {
  case pinned.get(digest_pin(), "digest") {
    Ok(digest) -> digest
    Error(Nil) -> {
      let digest = compute()
      pinned.put(digest_pin(), "digest", digest)
      digest
    }
  }
}

/// The albedo app directory, when the code server knows it.
pub fn app_dir() -> Result(String, Nil) {
  let found = lib_dir(Albedo)
  case decode.run(found, decode.list(decode.int)) {
    Ok(_) -> text.to_string(found)
    Error(_) -> Error(Nil)
  }
}

/// A v2 seal contains exactly 64 lowercase hexadecimal digits and a newline.
/// Old root-only seals are ignored. Seals are trusted builder output, not a
/// check against later edits: mutable copies must discard them before editing.
pub fn read_seal(app_dir: String) -> Result(String, Nil) {
  case read_head(app_dir) {
    Ok(<<sealed:bytes-size(64), "\n">>) -> {
      use sealed <- result.try(bit_array.to_string(sealed))
      case valid_digest(sealed) {
        True -> Ok(sealed)
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn compute() -> String {
  case app_dir() {
    Error(Nil) -> ""
    Ok(app_dir) ->
      case read_seal(app_dir) {
        Ok(sealed) -> sealed
        Error(Nil) -> tree_digest(app_dir)
      }
  }
}

/// The first 66 bytes of the seal, read without loading a larger file.
fn read_head(app_dir: String) -> Result(BitArray, Nil) {
  albedo_file.read_prefix(albedo_file.join(app_dir, seal_name), 66)
  |> result.replace_error(Nil)
}

fn valid_digest(text: String) -> Bool {
  text
  |> string.to_graphemes
  |> list.all(fn(character) { string.contains("0123456789abcdef", character) })
}

/// Seal only after every application's files and helper fixups are final.
/// Invalidate previous sidecars first; write the cache, then publish the seal.
pub fn seal_build(app_dir: String) -> Result(Nil, String) {
  use _ <- result.try(remove_seal(albedo_file.join(app_dir, seal_name)))
  use _ <- result.try(remove_seal(albedo_file.join(app_dir, ".build-digest")))
  extension_cache.clear(app_dir)
  case tree_digest(app_dir) {
    "" -> Error("unreadable_build")
    digest -> {
      case extension_cache.write(app_dir, digest, extensions.declared) {
        Ok(Nil) -> Nil
        Error(reason) ->
          log.warning("extension cache not written: " <> string.inspect(reason))
      }
      albedo_file.replace(
        albedo_file.join(app_dir, seal_name),
        <<digest:utf8, "\n">>,
        sync: False,
        mode: None,
      )
      |> result.replace_error("build digest not written")
    }
  }
}

fn remove_seal(path: String) -> Result(Nil, String) {
  case albedo_file.remove(path) {
    Ok(Nil) -> Ok(Nil)
    Error(albedo_file.WriteError(reason:)) ->
      case reason == atom.create("enoent") {
        True -> Ok(Nil)
        False -> Error("cannot remove build seal")
      }
  }
}

/// Hash the runtime output containing `app_dir`, including its dependencies.
/// A missing albedo ebin or unreadable output fails the identity.
pub fn tree_digest(app_dir: String) -> String {
  case file_info.read(albedo_file.join(app_dir, "ebin")) {
    Ok(file_info.Info(kind: file_info.Directory, ..)) ->
      applications_digest(albedo_file.dirname(app_dir))
    _ -> ""
  }
}

/// The digest of every application in the build `output`, the directory
/// that holds albedo's app beside its dependencies' (`<output>/<app>/ebin`):
/// each app's `ebin` and `priv` trees, by paths that start with the app's
/// name, or `""` when a path cannot be read. A sealed build's extension
/// cache holds functions of any of these applications, so it is keyed on
/// all of them, as is the build identity. The seal and
/// cache sidecars sit beside `ebin`, so they are never hashed.
fn applications_digest(output: String) -> String {
  case file_info.list_strict(output) {
    Error(_) -> ""
    Ok(names) ->
      case
        list.try_fold(names, [], fn(roots, name) {
          add_application_roots(output, roots, name)
        })
      {
        Ok([]) | Error(Nil) -> ""
        Ok(roots) -> digest_roots(roots)
      }
  }
}

fn add_application_roots(
  output: String,
  roots: List(#(String, String)),
  name: String,
) -> Result(List(#(String, String)), Nil) {
  let app = albedo_file.join(output, name)
  case file_info.read(albedo_file.join(app, "ebin")) {
    Ok(file_info.Info(kind: file_info.Directory, ..)) ->
      Ok([
        #(albedo_file.join(app, "ebin"), name <> "/ebin"),
        #(albedo_file.join(app, "priv"), name <> "/priv"),
        ..roots
      ])
    Ok(_) -> Ok(roots)
    Error(file_info.Missing) -> Ok(roots)
    Error(file_info.Unreadable(reason)) ->
      case reason == atom.create("enotdir") {
        True -> Ok(roots)
        False -> Error(Nil)
      }
  }
}

/// The digest of every regular file below each root, named by the root's
/// relative name and its path below the root.
fn digest_roots(roots: List(#(String, String))) -> String {
  case list.try_fold(roots, [], build_files) {
    Ok(files) ->
      files
      |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
      |> hash_files(crypto.new_hasher(crypto.Sha256))
    Error(Nil) -> ""
  }
}

/// Every regular file below `root`, as relative and absolute paths, added to
/// `files`.
fn build_files(
  files: List(#(String, String)),
  root: #(String, String),
) -> Result(List(#(String, String)), Nil) {
  let #(root, relative) = root
  case file_info.read(root) {
    Ok(file_info.Info(kind: file_info.Directory, ..)) ->
      walk(root, relative, files, 0)
    Ok(_) -> Ok(files)
    Error(file_info.Missing) -> Ok(files)
    Error(file_info.Unreadable(_)) -> Error(Nil)
  }
}

fn walk(
  directory: String,
  relative: String,
  files: List(#(String, String)),
  depth: Int,
) -> Result(List(#(String, String)), Nil) {
  use _ <- result.try(case depth > 256 {
    True -> Error(Nil)
    False -> Ok(Nil)
  })
  use names <- result.try(
    file_info.list_strict(directory) |> result.replace_error(Nil),
  )
  names
  |> list.filter(fn(name) {
    relative != "albedo/priv/python" || name != ".venv"
  })
  |> list.try_fold(files, fn(files, name) {
    let path = albedo_file.join(directory, name)
    let child = relative <> "/" <> name
    case file_info.read(path) {
      Error(_) -> Error(Nil)
      Ok(file_info.Info(kind: file_info.Directory, ..)) ->
        walk(path, child, files, depth + 1)
      Ok(file_info.Info(kind: file_info.Regular, ..)) ->
        Ok([#(child, path), ..files])
      Ok(_) -> Ok(files)
    }
  })
}

fn hash_files(files: List(#(String, String)), hasher: crypto.Hasher) -> String {
  case files {
    [] -> digest.hex(crypto.digest(hasher))
    [#(relative, path), ..rest] ->
      case albedo_file.read(path) {
        Ok(bytes) ->
          hasher
          |> crypto.hash_chunk(<<relative:utf8>>)
          |> crypto.hash_chunk(bytes)
          |> hash_files(rest, _)
        Error(Nil) -> ""
      }
  }
}

fn digest_pin() -> pinned.Pinned(String) {
  pinned.new("albedo/lifecycle/build_identity")
}

type Application {
  Albedo
}

@external(erlang, "code", "lib_dir")
fn lib_dir(app: Application) -> Dynamic
