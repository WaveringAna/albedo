//// The rows before a turn's cut, held as what the turn's history needs of
//// them once its strategy reads only the rows from the cut on (its
//// horizon). The turn loads only those rows and stands in placeholders for
//// the rest, keeping the newest entry before the cut real.

import albedo/history/conversation
import albedo/kernel/result_view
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
    renames: List(conversation.ProfileRename),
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
  let session = case prefix.last.source {
    Some(source) -> source.session
    None -> ""
  }
  let placeholder =
    transcript.Entry(
      placeholder_input,
      None,
      None,
      None,
      Some(transcript.SourceRef(session, 0)),
      None,
      False,
    )
  list.flatten([tail, [prefix.last], list.repeat(placeholder, prefix.count - 1)])
}

const placeholder_input =
  types.User("\u{0}albedo: an input before this turn's cut\u{0}")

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
