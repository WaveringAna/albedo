//// A table merged by id from layer files, such as a shipped default, a
//// remote copy, and a local override. The cache-ttl and context-limits
//// tables share it.
////
//// Each layer file is parsed once per revision (size and mtime). A malformed
//// file keeps that layer's last good entries. The typed table is rebuilt
//// only when a layer's revision or report changes. Both caches live in
//// persistent terms, so a lookup costs one stat per layer.

import albedo_bytes/term
import albedo_file/info as file_info
import albedo_process/pinned
import albedo_sdk/settings_store
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/list
import gleam/option.{type Option, None, Some}

/// Layer files above this size are not read.
const max_bytes = 1_048_576

/// One layer: its name and its file, if it has one.
pub type Layer {
  Layer(name: String, path: Option(String))
}

/// A layer as the table reports it.
pub type Report {
  Report(name: String, path: String, loaded: Bool, error: Option(String))
}

pub type Source(table) {
  Source(
    /// Separates this table's cached parses from every other table's.
    owner: String,
    /// Names the table in every error, such as `cache-ttl`.
    label: String,
    /// The layers in precedence order, later ones winning.
    layers: List(Layer),
    /// A parsed file's entries, checked enough to merge by id.
    validate: fn(Dynamic) -> Result(List(Dict(String, Dynamic)), String),
    /// The typed table from each layer's entries, in precedence order, and
    /// the layer reports.
    build: fn(List(#(String, Entries)), List(Report)) -> table,
  )
}

pub type Entries =
  List(Dict(String, Dynamic))

/// A layer file's size and POSIX mtime.
type Revision =
  #(Int, Int)

type Resolved {
  Resolved(
    name: String,
    path: Option(String),
    revision: Option(Revision),
    loaded: Bool,
    error: Option(String),
    entries: Entries,
  )
}

/// What decides whether a cached merged table is still current.
type Key =
  #(String, Option(String), Option(Revision), Bool, Option(String))

/// A file's parse at one revision, and the last good entries before it.
type Parsed {
  Parsed(revision: Revision, outcome: Result(Entries, String), last: Entries)
}

fn merged_tables() -> pinned.Pinned(#(List(Key), table)) {
  pinned.new("albedo_sdk/layered_table/merged")
}

fn parsed_layers(owner: String) -> pinned.Pinned(Parsed) {
  pinned.new("albedo_sdk/layered_table/parsed/" <> owner)
}

/// The merged table, rebuilt only when a layer changed.
pub fn table(source: Source(table)) -> table {
  let resolved = list.map(source.layers, resolve(source, _))
  let key = list.map(resolved, key)
  case pinned.get(merged_tables(), source.owner) {
    Ok(#(cached, table)) if cached == key -> table
    _ -> {
      let table =
        source.build(
          list.map(resolved, fn(layer) { #(layer.name, layer.entries) }),
          list.map(resolved, report),
        )
      pinned.put(merged_tables(), source.owner, #(key, table))
      table
    }
  }
}

/// Drops what is cached for a layer file that was just replaced: a new file
/// can have the same size and mtime as the one before it.
pub fn forget(owner: String, path: String) -> Nil {
  pinned.erase(parsed_layers(owner), path)
  pinned.erase(merged_tables(), owner)
}

fn resolve(source: Source(table), layer: Layer) -> Resolved {
  case layer.path {
    None ->
      Resolved(
        layer.name,
        None,
        None,
        False,
        Some("no shipped " <> source.label <> " table"),
        [],
      )
    Some(path) -> resolve_path(source, layer.name, path)
  }
}

fn resolve_path(source: Source(table), name: String, path: String) -> Resolved {
  let label = source.label
  let unread = fn(error) {
    Resolved(name, Some(path), None, False, Some(error), last(source, path))
  }
  case file_info.read(path) {
    Ok(file_info.Info(kind: file_info.Regular, size:, mtime:, ..))
      if size <= max_bytes
    -> resolve_regular(source, name, path, #(size, mtime))
    Ok(file_info.Info(kind: file_info.Regular, ..)) ->
      unread(label <> " table exceeds 1 MiB")
    Ok(_) -> unread(label <> " table is not a regular file")
    Error(file_info.Missing) -> {
      let error = case name {
        "default" -> Some("no shipped " <> label <> " table")
        _ -> None
      }
      Resolved(name, Some(path), None, False, error, [])
    }
    Error(file_info.Unreadable(_)) ->
      unread(label <> " table could not be read")
  }
}

fn resolve_regular(
  source: Source(table),
  name: String,
  path: String,
  revision: Revision,
) -> Resolved {
  case pinned.get(parsed_layers(source.owner), path) {
    Ok(Parsed(cached, Ok(entries), _)) if cached == revision ->
      Resolved(name, Some(path), Some(revision), True, None, entries)
    Ok(Parsed(cached, Error(reason), last)) if cached == revision ->
      Resolved(name, Some(path), Some(revision), False, Some(reason), last)
    _ -> parse(source, name, path, revision)
  }
}

/// A stable parse or shape failure is remembered for its revision. A read
/// failure keeps the last good entries but is retried on the next read, even
/// at that revision.
fn parse(
  source: Source(table),
  name: String,
  path: String,
  revision: Revision,
) -> Resolved {
  case settings_store.read_json(path) {
    Ok(raw) -> save(source, name, path, revision, source.validate(raw))
    Error(reason) ->
      case reason == atom.create("invalid") {
        True ->
          save(
            source,
            name,
            path,
            revision,
            Error(source.label <> " table is not valid JSON"),
          )
        False ->
          Resolved(
            name,
            Some(path),
            Some(revision),
            False,
            Some(source.label <> " table could not be read"),
            last(source, path),
          )
      }
  }
}

fn save(
  source: Source(table),
  name: String,
  path: String,
  revision: Revision,
  outcome: Result(Entries, String),
) -> Resolved {
  case outcome {
    Ok(entries) -> {
      pinned.put(
        parsed_layers(source.owner),
        path,
        Parsed(revision, outcome, entries),
      )
      Resolved(name, Some(path), Some(revision), True, None, entries)
    }
    Error(reason) -> {
      let last = last(source, path)
      pinned.put(
        parsed_layers(source.owner),
        path,
        Parsed(revision, outcome, last),
      )
      Resolved(name, Some(path), Some(revision), False, Some(reason), last)
    }
  }
}

/// The entries of the last good parse of `path`, if any.
fn last(source: Source(table), path: String) -> Entries {
  case pinned.get(parsed_layers(source.owner), path) {
    Ok(Parsed(last:, ..)) -> last
    Error(Nil) -> []
  }
}

fn key(layer: Resolved) -> Key {
  #(layer.name, layer.path, layer.revision, layer.loaded, layer.error)
}

fn report(layer: Resolved) -> Report {
  Report(layer.name, option.unwrap(layer.path, ""), layer.loaded, layer.error)
}

/// An entry map is already a dynamic value, which the table decoders read.
pub fn entry_value(entry: Dict(String, Dynamic)) -> Dynamic {
  term.to_dynamic(entry)
}
