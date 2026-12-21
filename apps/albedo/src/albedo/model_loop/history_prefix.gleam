//// The rows before a turn's cut, held as what the turn's history needs of
//// them once its strategy reads only the rows from the cut on (its
//// horizon). The turn loads only those rows and stands in placeholders for
//// the rest, keeping the newest entry before the cut real. `exact` says
//// when the loop's comparisons of a request with its history could differ
//// from the whole history's, and reads in what they need.

import albedo/history/conversation
import albedo/kernel/result_view
import albedo_model as types
import albedo_process/local
import albedo_sdk/compaction
import albedo_sdk/transcript
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/reference
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}

/// Where a prefix was cut and what it was read under. A prefix read under
/// another key no longer describes the rows.
pub type Key {
  Key(
    cut: Int,
    provider: String,
    protocol: types.Protocol,
    renames: List(conversation.ProfileRename),
    revision: Int,
  )
}

/// The projected inputs of the rows before the cut: how many, the newest,
/// where each user message is and what the other inputs are, by
/// fingerprint, and the ids of their python calls.
pub opaque type Prefix {
  Prefix(
    key: Key,
    count: Int,
    last: transcript.Entry,
    users: Dict(Int, List(#(Int, Int))),
    others: Dict(Int, Option(Int)),
    cells: Set(String),
  )
}

/// A turn's prefix, how to read single rows before its cut, and how to read
/// the turn's whole history, chronological, when it must.
pub opaque type Window {
  Window(
    prefix: Prefix,
    rows: fn(List(Int)) -> Result(List(transcript.Entry), String),
    read: fn() -> Result(List(transcript.Entry), String),
    cache: local.Key(reference.Reference, Cache),
  )
}

/// Splits chronological `entries` at the first input of the key's cut row;
/// the inputs before it are the prefix. `Error` when there is none, or the
/// cut row's inputs do not begin there.
pub fn split(
  entries: List(transcript.Entry),
  key: Key,
) -> Result(#(Prefix, List(transcript.Entry)), Nil) {
  let #(before, rest) = list.split_while(entries, before_cut(_, key.cut))
  case list.reverse(before), rest {
    [last, ..], [transcript.Entry(source: Some(first), ..), ..]
      if first.seq == key.cut
    -> {
      let inputs = list.map(before, fn(entry) { entry.input })
      let others =
        list.filter_map(before, fn(entry) {
          case entry.input {
            types.User(_) -> Error(Nil)
            input -> Ok(#(fingerprint(input), seq(entry)))
          }
        })
      Ok(#(
        Prefix(
          key,
          list.length(before),
          last,
          users(before),
          dict.from_list(others),
          result_view.cell_calls(inputs),
        ),
        rest,
      ))
    }
    _, _ -> Error(Nil)
  }
}

/// Each text a user message before the cut holds, with the index and row
/// of each message that holds it, oldest first.
fn users(before: List(transcript.Entry)) -> Dict(Int, List(#(Int, Int))) {
  list.index_fold(before, dict.new(), fn(users, entry, index) {
    case entry.input, entry.source {
      types.User(_), Some(source) ->
        dict.upsert(users, fingerprint(entry.input), fn(held) {
          [#(index, source.seq), ..option.unwrap(held, [])]
        })
      _, _ -> users
    }
  })
  |> dict.map_values(fn(_, held) { list.reverse(held) })
}

/// Whether `entry` comes before the cut: a row before it, or what a
/// projection merged before the cut row's first input.
fn before_cut(entry: transcript.Entry, cut: Int) -> Bool {
  case entry.source {
    Some(source) -> source.seq < cut
    None -> True
  }
}

pub fn key(prefix: Prefix) -> Key {
  prefix.key
}

/// The turn's newest-first history: `tail`, read from the cut on, then the
/// prefix's newest entry and a placeholder for each input before it.
pub fn history(
  prefix: Prefix,
  tail: List(transcript.Entry),
) -> List(transcript.Entry) {
  list.flatten([tail, [prefix.last], list.repeat(placeholder, prefix.count - 1)])
}

const placeholder_input =
  types.User("\u{0}albedo: an input before this turn's cut\u{0}")

/// What stands for each input before the cut but the newest. `exact` reads
/// the whole history for a request that holds it.
const placeholder =
  transcript.Entry(placeholder_input, None, None, None, None, None, False)

pub fn window(
  prefix: Prefix,
  rows: fn(List(Int)) -> Result(List(transcript.Entry), String),
  read: fn() -> Result(List(transcript.Entry), String),
) -> Window {
  Window(
    prefix,
    rows,
    read,
    local.key("albedo/history_prefix", reference.new()),
  )
}

type Cache {
  Partial(Dict(Int, transcript.Entry))
  Read(Result(List(transcript.Entry), String))
}

/// Share one read across callbacks that cannot return an updated loop state.
/// The turn process drops the result on return or exception.
pub fn with_reads(window: Option(Window), run: fn() -> a) -> a {
  case window {
    None -> run()
    Some(window) -> {
      let prefix = window.prefix
      let known = dict.from_list([#(prefix.count - 1, prefix.last)])
      local.with_value(window.cache, Partial(known), run)
    }
  }
}

pub fn loaded(window: Window) -> Bool {
  case local.get(window.cache) {
    Some(Read(Ok(_))) -> True
    _ -> False
  }
}

fn read_prefix(window: Window) -> Result(List(transcript.Entry), String) {
  case local.get(window.cache) {
    Some(Read(read)) -> read
    slot -> {
      let read =
        window.read()
        |> result.map(fn(entries) {
          list.take_while(entries, before_cut(_, window.prefix.key.cut))
          |> list.reverse
        })
      case slot {
        Some(_) -> local.put(window.cache, Read(read))
        None -> Nil
      }
      read
    }
  }
}

/// Each request sees just its own matches. The next probe need only fetch
/// indices that none of the earlier probes asked for.
fn read_users(
  window: Window,
  rows: List(#(Int, Int)),
) -> Result(Dict(Int, transcript.Entry), String) {
  let slot = local.get(window.cache)
  let known = case slot {
    Some(Partial(known)) -> known
    _ -> dict.new()
  }
  let missing = list.filter(rows, fn(row) { !dict.has_key(known, row.0) })
  use entries <- result.map(case missing {
    [] -> Ok(known)
    _ -> {
      use read <- result.map(window.rows(list.map(missing, fn(row) { row.1 })))
      let added =
        dict.from_list(list.zip(list.map(missing, fn(row) { row.0 }), read))
      let entries = dict.merge(known, added)
      case slot {
        Some(Partial(_)) -> local.put(window.cache, Partial(entries))
        _ -> Nil
      }
      entries
    }
  })
  dict.take(entries, list.map(rows, fn(row) { row.0 }))
}

/// How many inputs the prefix projects to, its newest included.
pub fn count(window: Window) -> Int {
  window.prefix.count
}

pub type Comparison {
  Matched(List(transcript.Entry))
  ReadWhole(reason: Refusal, last_unshared: Option(Int))
}

pub type Refusal {
  Placeholder(request_index: Int)
  Fingerprint(request_index: Int, prefix_seq: Option(Int))
  ReadsDifferently(tail_index: Int, seq: Option(Int))
}

fn seq(entry: transcript.Entry) -> Option(Int) {
  option.map(entry.source, fn(source) { source.seq })
}

/// The history with possible user matches read in, or why it needs a whole read.
pub fn exact(
  window: Window,
  history: List(transcript.Entry),
  items: List(types.Input),
) -> Result(Comparison, String) {
  let Prefix(count:, users:, others:, cells:, ..) = window.prefix
  let tail = list.take(history, list.length(history) - count)
  let chronological = list.reverse(history)
  let shared =
    compaction.common_suffix(
      list.map(chronological, fn(entry) { entry.input }),
      items,
    )
  let kept = list.take(items, list.length(items) - shared)
  let rows =
    list.try_fold(kept, #(0, dict.new()), fn(acc, item) {
      let #(index, rows) = acc
      case item {
        _ if item == placeholder_input -> Error(Placeholder(index))
        types.User(_) -> {
          let hash = fingerprint(item)
          case dict.get(users, hash) {
            Ok(matches) -> Ok(#(index + 1, dict.insert(rows, hash, matches)))
            Error(Nil) -> Ok(#(index + 1, rows))
          }
        }
        _ ->
          case dict.get(others, fingerprint(item)) {
            Ok(seq) -> Error(Fingerprint(index, seq))
            Error(Nil) -> Ok(#(index + 1, rows))
          }
      }
    })
  case reads_differently(cells, tail), rows {
    Error(reason), _ | _, Error(reason) -> {
      let last = list.drop(history, shared) |> list.first |> option.from_result
      Ok(ReadWhole(reason, option.then(last, seq)))
    }
    Ok(_), Ok(#(_, groups)) -> {
      let rows = list.flatten(dict.values(groups))
      use <- bool.guard(rows == [], Ok(Matched(history)))
      use read <- result.map(read_users(window, rows))
      let prefix =
        list.take(chronological, count)
        |> list.index_map(fn(entry, index) {
          dict.get(read, index) |> result.unwrap(entry)
        })
      Matched(list.append(tail, list.reverse(prefix)))
    }
  }
}

/// Stop at a result rendered as a cell only because of a call before the cut.
fn reads_differently(
  cells: Set(String),
  tail: List(transcript.Entry),
) -> Result(Int, Refusal) {
  let own = result_view.cell_calls(list.map(tail, fn(entry) { entry.input }))
  list.try_fold(tail, 0, fn(index, entry) {
    case entry.input {
      types.ToolOutput(id, _, _) ->
        case set.contains(cells, id) && !set.contains(own, id) {
          True -> Error(ReadsDifferently(index, seq(entry)))
          False -> Ok(index + 1)
        }
      _ -> Ok(index + 1)
    }
  })
}

pub fn refusal_message(
  window: Window,
  reason: Refusal,
  last: Option(Int),
) -> String {
  let row = fn(seq) { option.map(seq, int.to_string) |> option.unwrap("none") }
  let detail = case reason {
    Placeholder(index) -> "placeholder request_index=" <> int.to_string(index)
    Fingerprint(index, seq) ->
      "fingerprint request_index="
      <> int.to_string(index)
      <> " prefix_seq="
      <> row(seq)
    ReadsDifferently(index, seq) ->
      "reads_differently tail_index="
      <> int.to_string(index)
      <> " seq="
      <> row(seq)
  }
  "cut="
  <> int.to_string(window.prefix.key.cut)
  <> " reason="
  <> detail
  <> " last_unshared_seq="
  <> row(last)
}

/// `history`, newest first as `history` built it, with the prefix read
/// whole in place of its placeholders.
pub fn whole(
  window: Window,
  history: List(transcript.Entry),
) -> Result(List(transcript.Entry), String) {
  use prefix <- result.map(read_prefix(window))
  let tail = list.take(history, list.length(history) - window.prefix.count)
  list.append(tail, prefix)
}

/// A 32-bit hash: two inputs with different fingerprints differ, and a
/// shared one only costs a read.
fn fingerprint(input: types.Input) -> Int {
  phash2(input, 4_294_967_296)
}

@external(erlang, "erlang", "phash2")
fn phash2(input: types.Input, range: Int) -> Int
