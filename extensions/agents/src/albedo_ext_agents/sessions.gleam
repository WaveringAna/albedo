//// Sessions as agents find them: every session, most recently active first,
//// narrowed to one directory and to those a query names or talks about.

import albedo_sdk/history as conversation
import albedo_sdk/rpc
import albedo_sdk/search
import albedo_sdk/storage
import gleam/bool
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string

pub type Search {
  Search(
    query: String,
    cwd: String,
    open_only: Bool,
    top_level_only: Bool,
    offset: Int,
    limit: Int,
  )
}

pub fn arguments(
  args: dynamic.Dynamic,
  extra: List(String),
) -> Result(Search, String) {
  rpc.args(
    args,
    ["query", "cwd", "limit", "offset", "open_only", "top_level_only", ..extra],
    {
      use query <- decode.field("query", decode.string)
      use cwd <- decode.field("cwd", decode.string)
      use limit <- decode.field("limit", decode.int)
      use offset <- decode.field("offset", decode.int)
      use open <- decode.optional_field("open_only", True, decode.bool)
      use roots <- decode.optional_field("top_level_only", False, decode.bool)
      decode.success(Search(
        query,
        cwd,
        open,
        roots,
        int.max(offset, 0),
        int.clamp(limit, 1, 100),
      ))
    },
    "query and cwd must be strings; limit and offset integers; open_only and top_level_only booleans",
  )
}

pub fn encode(search: Search) -> json.Json {
  json.object([
    #("query", json.string(search.query)),
    #("cwd", json.string(search.cwd)),
    #("open_only", json.bool(search.open_only)),
    #("top_level_only", json.bool(search.top_level_only)),
    #("limit", json.int(search.limit)),
    #("offset", json.int(search.offset)),
  ])
}

/// One message row that contains the query, with the text around it.
pub type Hit {
  Hit(seq: Int, preview: String)
}

/// A session and its newest hits; none when only its name matched, or when
/// there was no query.
pub type Found {
  Found(info: conversation.Info, hits: List(Hit))
}

/// Hits kept per session: enough to show why it matched.
const hits_per_session = 3

pub fn page(
  db: storage.Storage,
  caller: String,
  search: Search,
) -> Result(List(Found), String) {
  find(
    db,
    caller,
    search.query,
    search.cwd,
    search.open_only,
    search.top_level_only,
    search.offset,
    search.limit,
  )
}

/// A page of `limit` sessions after the first `offset` of every session
/// opened in `cwd` ("" for all), most recently active first. A nonblank
/// `query` keeps those whose title, given name, or family name contains it
/// case-insensitively, and those whose messages do; sessions are searched in
/// order until the page is full, skipping those the text index rules out.
/// Open-only and top-level-only predicates narrow storage rows before search
/// and pagination; the discovery interface supplies their defaults.
/// The caller's own messages are not searched: they would always hold the
/// query.
pub fn find(
  db: storage.Storage,
  caller: String,
  query: String,
  cwd: String,
  open_only: Bool,
  top_level_only: Bool,
  offset: Int,
  limit: Int,
) -> Result(List(Found), String) {
  use listed <- result.try(conversation.sessions(
    db,
    cwd,
    open_only,
    top_level_only,
  ))
  case string.trim(query) {
    "" ->
      listed
      |> list.drop(offset)
      |> list.take(limit)
      |> list.map(fn(pair) { Found(pair.0, []) })
      |> Ok
    _ -> {
      use needle <- result.try(search.needle(query))
      use candidates <- result.try(search.candidates(db, needle))
      let searched = fn(session) {
        session != caller
        && option.map(candidates, set.contains(_, session))
        |> option.unwrap(True)
      }
      matching(db, searched, needle, listed, offset + limit, [])
      |> result.map(list.drop(_, offset))
    }
  }
}

/// The first `count` of `listed` whose names or messages hold `needle`,
/// reading the messages only of sessions `searched` keeps.
fn matching(
  db: storage.Storage,
  searched: fn(String) -> Bool,
  needle: String,
  listed: List(#(conversation.Info, String)),
  count: Int,
  found: List(Found),
) -> Result(List(Found), String) {
  case listed {
    [#(info, name), ..rest] if count > 0 -> {
      use hits <- result.try(hits(db, searched, info.id, needle))
      let named =
        string.contains(string.lowercase(info.title <> "\n" <> name), needle)
      case hits, named {
        [], False -> matching(db, searched, needle, rest, count, found)
        _, _ ->
          matching(db, searched, needle, rest, count - 1, [
            Found(info, hits),
            ..found
          ])
      }
    }
    _ -> Ok(list.reverse(found))
  }
}

fn hits(
  db: storage.Storage,
  searched: fn(String) -> Bool,
  session: String,
  needle: String,
) -> Result(List(Hit), String) {
  use <- bool.guard(!searched(session), Ok([]))
  use matches <- result.map(search.newest(db, session, needle, hits_per_session))
  list.map(matches, fn(match) {
    Hit(match.seq, search.preview(match.text, needle))
  })
}
