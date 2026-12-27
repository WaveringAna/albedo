//// The rows before a turn's cut, held as what the turn's history needs of
//// them once its strategy reads only the rows from the cut on (its
//// horizon). The turn loads only those rows and the newest entry before the
//// cut, and counts the rest.

import albedo/kernel/execution/result_view
import albedo/records/history/profile_names
import albedo_model as types
import albedo_process/local
import albedo_sdk/transcript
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
    renames: List(profile_names.ProfileRename),
    revision: Int,
  )
}

/// The rows before the cut: how many, the newest, and the ids of their
/// python calls.
pub opaque type Prefix {
  Prefix(key: Key, count: Int, last: transcript.Entry, cells: Set(String))
}

/// A turn's prefix, and how to read the turn's whole history, chronological,
/// when it must.
pub opaque type Window {
  Window(
    prefix: Prefix,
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
      Ok(#(
        Prefix(key, list.length(before), last, result_view.cell_calls(inputs)),
        rest,
      ))
    }
    _, _ -> Error(Nil)
  }
}

/// `before`, a prefix cut earlier, and the inputs `piece` splits off before
/// a later cut, as one prefix over the rows both cover, under `piece`'s key.
pub fn extended(before: Prefix, piece: Prefix) -> Prefix {
  Prefix(
    piece.key,
    before.count + piece.count,
    piece.last,
    set.union(before.cells, piece.cells),
  )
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
/// prefix's newest entry. The `omitted` inputs before it are only counted.
pub fn history(
  prefix: Prefix,
  tail: List(transcript.Entry),
) -> List(transcript.Entry) {
  list.append(tail, [prefix.last])
}

pub fn window(
  prefix: Prefix,
  read: fn() -> Result(List(transcript.Entry), String),
) -> Window {
  Window(prefix, read, local.key("albedo/history_prefix", reference.new()))
}

type Cache {
  Unread
  Read(Result(List(transcript.Entry), String))
}

/// Share one read across callbacks that cannot return an updated loop state.
/// The turn process drops the result on return or exception.
pub fn with_reads(window: Option(Window), run: fn() -> a) -> a {
  case window {
    None -> run()
    Some(window) -> local.with_value(window.cache, Unread, run)
  }
}

/// How many inputs the prefix projects to, its newest included.
pub fn count(window: Window) -> Int {
  window.prefix.count
}

/// How many inputs come before the turn's history, which starts at the
/// prefix's newest.
pub fn omitted(window: Window) -> Int {
  window.prefix.count - 1
}

/// The entries of `history`, newest first, from the cut on.
pub fn tail(history: List(transcript.Entry)) -> List(transcript.Entry) {
  list.take(history, list.length(history) - 1)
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

/// `history`, newest first as `history` built it, with the prefix read whole.
pub fn whole(
  window: Window,
  history: List(transcript.Entry),
) -> Result(List(transcript.Entry), String) {
  use prefix <- result.map(read_prefix(window))
  list.append(tail(history), prefix)
}

pub type Refusal {
  ReadsDifferently(tail_index: Int, seq: Option(Int))
}

/// Stop at a result rendered as a cell only because of a call before the cut.
pub fn reads_differently(
  window: Window,
  tail: List(transcript.Entry),
) -> Result(Int, Refusal) {
  let own = result_view.cell_calls(list.map(tail, fn(entry) { entry.input }))
  list.try_fold(tail, 0, fn(index, entry) {
    case entry.input {
      types.ToolOutput(id, _, _) ->
        case set.contains(window.prefix.cells, id) && !set.contains(own, id) {
          True -> Error(ReadsDifferently(index, seq(entry)))
          False -> Ok(index + 1)
        }
      _ -> Ok(index + 1)
    }
  })
}

fn seq(entry: transcript.Entry) -> Option(Int) {
  option.map(entry.source, fn(source) { source.seq })
}

pub fn refusal_message(window: Window, reason: Refusal) -> String {
  let row = fn(seq) { option.map(seq, int.to_string) |> option.unwrap("none") }
  let ReadsDifferently(index, seq) = reason
  let detail =
    "reads_differently tail_index="
    <> int.to_string(index)
    <> " seq="
    <> row(seq)
  "cut=" <> int.to_string(window.prefix.key.cut) <> " reason=" <> detail
}
