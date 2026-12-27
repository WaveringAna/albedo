//// The names `GET /stats` reports configured servers' tools by.

import albedo_ext_mcp/catalog/catalogue
import albedo_ext_mcp/generated/sql/host/stats_sql
import albedo_sdk/storage
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// `server/tool`, as `mcp.call` takes it, for each recorded name that is a
/// saved catalogue's advertised name. A name whose hash differs, as after a
/// server was renamed to one that spells the same, matches by the rest of
/// the advertised name when that names one operation.
pub fn tool_names(
  db: storage.Storage,
  recorded: List(String),
) -> Result(List(#(String, String)), String) {
  use rows <- result.map(storage.reading(db, stats_sql.catalogues))
  list.flat_map(rows, fn(row) {
    case catalogue.saved(Some(row.catalogue)) {
      Some(#(operations, _)) -> operations
      None -> []
    }
  })
  |> call_names(recorded)
}

/// `tool_names` over the operations of the saved catalogues.
pub fn call_names(
  operations: List(catalogue.Operation),
  recorded: List(String),
) -> List(#(String, String)) {
  let exact =
    list.map(operations, fn(operation) {
      #(operation.advertised, call_name(operation))
    })
    |> dict.from_list
  let by_prefix = prefixes(operations)
  list.filter_map(recorded, fn(name) {
    dict.get(exact, name)
    |> result.lazy_or(fn() {
      hashless(name)
      |> result.try(dict.get(by_prefix, _))
      |> result.flatten
    })
    |> result.map(fn(called) { #(name, called) })
  })
}

fn call_name(operation: catalogue.Operation) -> String {
  operation.server <> "/" <> operation.raw
}

/// Each advertised name without its hash, with the one operation it names,
/// or an error when several share it.
fn prefixes(
  operations: List(catalogue.Operation),
) -> Dict(String, Result(String, Nil)) {
  list.fold(operations, dict.new(), fn(prefixes, operation) {
    case hashless(operation.advertised) {
      Ok(prefix) -> add_prefix(prefixes, prefix, call_name(operation))
      Error(Nil) -> prefixes
    }
  })
}

fn add_prefix(
  prefixes: Dict(String, Result(String, Nil)),
  prefix: String,
  called: String,
) -> Dict(String, Result(String, Nil)) {
  dict.upsert(prefixes, prefix, fn(known) {
    case known {
      None -> Ok(called)
      Some(Ok(name)) if name == called -> Ok(name)
      Some(_) -> Error(Nil)
    }
  })
}

/// `name` without the `_` and ten hex digits an advertised name ends with.
/// Advertised names are ASCII, so bytes are characters.
fn hashless(name: String) -> Result(String, Nil) {
  let bytes = <<name:utf8>>
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(size <= 11, Error(Nil))
  use tail <- result.try(bit_array.slice(bytes, size - 11, 11))
  case tail {
    <<"_":utf8, hash:bytes>> ->
      case is_hex(hash) {
        True ->
          bit_array.slice(bytes, 0, size - 11)
          |> result.try(bit_array.to_string)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn is_hex(bytes: BitArray) -> Bool {
  case bytes {
    <<byte, rest:bytes>> ->
      { byte >= 0x30 && byte <= 0x39 || byte >= 0x61 && byte <= 0x66 }
      && is_hex(rest)
    _ -> True
  }
}
