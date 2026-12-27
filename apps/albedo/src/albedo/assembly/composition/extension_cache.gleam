//// The installed extension declarations of a sealed build, decoded instead
//// of calling every extension's constructor on boot. Functions in the term
//// refer to the sealed beams by module, index, and checksum, in albedo's
//// application and in the workspace packages beside it, such as the SDK.
//// The cache and build identity share the digest of every application.
//// The cache is only read beside the matching key its seal wrote.

import albedo_bytes/term_codec
import albedo_bytes/text
import albedo_env
import albedo_file
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

const cache_name = ".extensions.etf"

/// The key the cache was written for, a SHA-256 in hex and a newline,
/// written after the cache so a cache without one is never read.
const key_name = ".extensions-key"

/// Names a declaration must not capture: the cache is written only when two
/// constructions under different values for all of them agree.
const environment = [
  "HOME", "ALBEDO_HOME", "USER", "PATH", "TMPDIR", "XDG_CONFIG_HOME",
]

/// Why `write` left the cache unwritten.
pub type WriteError {
  /// A declaration captured the environment, so the cache file was removed.
  EnvironmentDependent
  /// The cache file could not be written, with `file:write_file/2`'s reason.
  NotWritten(reason: Dynamic)
}

/// The declarations cached beside this build's key. A missing key or cache,
/// or a cache written for another key, is an error.
pub fn load() -> Result(config, Nil) {
  use app_dir <- result.try(app_dir())
  case
    albedo_file.read(albedo_file.join(app_dir, key_name)),
    albedo_file.read(albedo_file.join(app_dir, cache_name))
  {
    Ok(<<key:bytes-size(64), "\n">>), Ok(cached) -> {
      // The cache holds functions of the sealed beams, which `safe` decoding
      // refuses while their modules are not yet loaded.
      use term <- result.try(
        albedo_protect.attempt(fn() { binary_to_term(cached) })
        |> result.replace_error(Nil),
      )
      case term_codec.tuple(term) {
        Ok([cached_key, config]) ->
          case term_codec.binary(cached_key) == Ok(key) {
            True -> Ok(coerce(config))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }
    _, _ -> Error(Nil)
  }
}

/// Writes the cache for `key`, a 64-character hex digest of every
/// application in the build, into `app_dir` when two calls of `construct`
/// under different user environments agree, then the key beside it. A
/// declaration that captured HOME, PATH, or the like is left uncached. The
/// environment is restored before this returns. When `construct` crashes,
/// the environment is restored and then this panics with the crash.
pub fn write(
  app_dir: String,
  key: String,
  construct: fn() -> config,
) -> Result(Nil, WriteError) {
  let saved =
    list.map(environment, fn(name) { #(name, albedo_env.lookup(name)) })
  let constructed = fn(tag) {
    list.each(environment, fn(name) {
      albedo_env.set(name, "/albedo-seal-" <> tag <> "/" <> name)
    })
    construct()
  }
  let #(first, second) =
    albedo_protect.finally(
      run: fn() { #(constructed("a"), constructed("b")) },
      after: fn() { list.each(saved, restore) },
    )
  clear(app_dir)
  case first == second {
    True -> {
      let stored =
        written(
          albedo_file.join(app_dir, cache_name),
          term_codec.encode(#(key, first)),
        )
        |> result.try(fn(_) {
          written(albedo_file.join(app_dir, key_name), <<key:utf8, "\n">>)
        })
      case stored {
        Ok(Nil) -> Ok(Nil)
        Error(error) -> {
          clear(app_dir)
          Error(error)
        }
      }
    }
    False -> Error(EnvironmentDependent)
  }
}

/// Copies the cache and its key from the app directory `from` into `to`, the
/// key last, so a copy of a sealed app keeps the declarations its beams
/// were sealed with. Copies nothing when `from` holds no keyed cache, and a
/// failed copy leaves `to` without one.
pub fn carry(from: String, to: String) -> Nil {
  case
    albedo_file.read(albedo_file.join(from, cache_name)),
    albedo_file.read(albedo_file.join(from, key_name))
  {
    Ok(cache), Ok(key) -> {
      let copied =
        written(albedo_file.join(to, cache_name), cache)
        |> result.try(fn(_) { written(albedo_file.join(to, key_name), key) })
      case copied {
        Ok(Nil) -> Nil
        Error(_) -> clear(to)
      }
    }
    _, _ -> Nil
  }
}

/// Removes the cache and its key from `app_dir`, if they are there.
pub fn clear(app_dir: String) -> Nil {
  albedo_file.delete(albedo_file.join(app_dir, key_name))
  albedo_file.delete(albedo_file.join(app_dir, cache_name))
}

fn written(file: String, bytes: BitArray) -> Result(Nil, WriteError) {
  albedo_file.write(file, bytes)
  |> result.map_error(fn(err) { NotWritten(atom.to_dynamic(err.reason)) })
}

fn app_dir() -> Result(String, Nil) {
  let found = lib_dir(Albedo)
  case decode.run(found, decode.list(decode.int)) {
    Ok(_) -> text.to_string(found)
    Error(_) -> Error(Nil)
  }
}

/// Puts back a variable as `albedo_env.lookup` read it.
fn restore(entry: #(String, Option(String))) -> Nil {
  case entry {
    #(name, Some(value)) -> albedo_env.set(name, value)
    #(name, None) -> albedo_env.unset(name)
  }
}

type Application {
  Albedo
}

@external(erlang, "code", "lib_dir")
fn lib_dir(app: Application) -> Dynamic

@external(erlang, "erlang", "binary_to_term")
fn binary_to_term(bytes: BitArray) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> a
