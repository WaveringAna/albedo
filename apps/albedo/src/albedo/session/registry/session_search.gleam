//// Merge name and transcript matches in collection order. The index stores
//// trigrams without positions, so only a decoded row can confirm a match.

import albedo/generated/sql/records/storage/transcript/transcript_rows_sql as rows
import albedo/generated/sql/session/registry/session_collection_sql.{
  type CollectionPageRow as Key,
}
import albedo/records/storage/transcript/transcript_rows
import albedo_bytes/scalars
import albedo_sdk/search
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub type Matches {
  Matches(keys: List(Key), excerpts: Dict(String, String))
}

type Query {
  Query(
    db: sqlight.Connection,
    needle: String,
    terms: String,
    limit: Int,
    select: fn(List(String)) -> Result(List(Key), String),
  )
}

/// `select` applies the same filters, cursor and sort as the metadata query.
pub fn merge(
  db: sqlight.Connection,
  text: Option(String),
  metadata: List(Key),
  limit: Int,
  select: fn(List(String)) -> Result(List(Key), String),
) -> Result(Matches, String) {
  let initial = Matches(metadata, dict.new())
  let pattern = option.unwrap(text, "")
  case scalars.length(pattern) < 3 || string.contains(pattern, "\u{0000}") {
    True -> Ok(initial)
    False -> {
      let needle = string.lowercase(pattern)
      let terms = transcript_rows.index_query(search.index_terms(needle))
      let query = Query(db, needle, terms, limit, select)
      batches(query, 9_223_372_036_854_775_807, initial)
    }
  }
}

const batch_size = 4096

// Transcript sequence and session activity are different orders. Keep only
// the best page so far, but let an older row displace any session on it.
fn batches(
  query: Query,
  before: Int,
  found: Matches,
) -> Result(Matches, String) {
  use candidates <- result.try(rows.search_rows(
    db: query.db,
    query: query.terms,
    before:,
    limit: batch_size,
  ))
  case list.last(candidates) {
    Error(_) -> Ok(found)
    Ok(last) -> {
      // list.group prepends each row. Feed it the oldest first so each
      // session starts verification at its newest candidate.
      let grouped =
        list.group(list.reverse(candidates), fn(row) { row.session })
      let previous = list.map(found.keys, fn(key) { key.id })
      use ordered <- result.try(
        query.select(list.append(previous, dict.keys(grouped))),
      )
      let pending = dict.drop(grouped, previous)
      use matches <- result.try(
        confirm(query, ordered, pending, found.excerpts, query.limit, []),
      )
      case list.length(candidates) < batch_size {
        True -> Ok(matches)
        False -> batches(query, last.seq - 1, matches)
      }
    }
  }
}

// A false positive frees a slot for the next session in collection order.
// Check a small group at a time even when just one slot remains.
fn confirm(
  query: Query,
  ordered: List(Key),
  pending: Dict(String, List(rows.SearchRowsRow)),
  excerpts: Dict(String, String),
  left: Int,
  kept: List(Key),
) -> Result(Matches, String) {
  case ordered == [] || left == 0 {
    True -> {
      let ids = list.map(kept, fn(key) { key.id })
      Ok(Matches(list.reverse(kept), dict.take(excerpts, ids)))
    }
    False -> {
      let #(group, rest) = list.split(ordered, int.clamp(left, 16, 200))
      let candidates =
        list.flat_map(group, fn(key) {
          dict.get(pending, key.id) |> result.unwrap([])
        })
      use excerpts <- result.try(verify(query, candidates, excerpts))
      let matches =
        list.filter(group, fn(key) {
          !dict.has_key(pending, key.id) || dict.has_key(excerpts, key.id)
        })
        |> list.take(left)
      confirm(
        query,
        rest,
        pending,
        excerpts,
        left - list.length(matches),
        list.append(list.reverse(matches), kept),
      )
    }
  }
}

// The payload query takes a byte-bounded prefix, always including one row.
fn verify(
  query: Query,
  candidates: List(rows.SearchRowsRow),
  excerpts: Dict(String, String),
) -> Result(Dict(String, String), String) {
  let remaining =
    list.drop_while(candidates, fn(row) { dict.has_key(excerpts, row.session) })
  case remaining {
    [] -> Ok(excerpts)
    _ -> {
      let seqs =
        json.array(list.take(remaining, 64), fn(row) { json.int(row.seq) })
      use payloads <- result.try(rows.search_payloads(
        db: query.db,
        seqs: json.to_string(seqs),
        bytes: 524_288,
      ))
      use <- bool.guard(
        payloads == [],
        Error("missing transcript search candidate"),
      )
      let excerpts =
        list.fold(payloads, excerpts, fn(acc, row) {
          remember(query.needle, acc, row)
        })
      verify(query, list.drop(remaining, list.length(payloads)), excerpts)
    }
  }
}

fn remember(
  needle: String,
  excerpts: Dict(String, String),
  row: rows.SearchPayloadsRow,
) -> Dict(String, String) {
  use <- bool.guard(dict.has_key(excerpts, row.session), excerpts)
  case search.matching_text(row.payload, needle) {
    None -> excerpts
    Some(text) -> {
      let preview = search.preview(text, needle) |> scalars.take(400)
      dict.insert(excerpts, row.session, preview)
    }
  }
}
