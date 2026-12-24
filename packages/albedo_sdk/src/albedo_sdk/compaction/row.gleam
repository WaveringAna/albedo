//// One row of history a compaction strategy sees, and the rows it answers.
//// A history row keeps the whole transcript entry it came from and its part
//// within that stored row; a row a strategy wrote has an entry with only an
//// input.

import albedo_model as types
import albedo_sdk/transcript
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub opaque type Row {
  Row(entry: transcript.Entry, part: Int)
}

/// A row the strategy wrote: no stored row, no time.
pub fn wrote(input: types.Input) -> Row {
  Row(transcript.Entry(input, None, None, None, None, None, False), 0)
}

/// The same row with another input, keeping its entry and identity.
pub fn rewrite(row: Row, input: types.Input) -> Row {
  Row(transcript.Entry(..row.entry, input:), row.part)
}

pub fn input(row: Row) -> types.Input {
  row.entry.input
}

/// The time the model sees on the row, when it has one.
pub fn time(row: Row) -> Option(Int) {
  transcript.model_timestamp(row.entry)
}

/// The entry this row carries.
pub fn entry(row: Row) -> transcript.Entry {
  row.entry
}

/// Whether two rows are the same history row: same stored seq and part.
pub fn same(a: Row, b: Row) -> Bool {
  case origin(a), origin(b) {
    Some(left), Some(right) -> left == right
    _, _ -> False
  }
}

@internal
pub fn origin(row: Row) -> Option(#(String, Int, Int)) {
  case row.entry.source {
    Some(transcript.SourceRef(session, seq)) -> Some(#(session, seq, row.part))
    None -> None
  }
}

/// Host-only: the history rows of `entries`, oldest first. Every entry must
/// carry its stored source; entries projected from one stored row get
/// consecutive parts.
@internal
pub fn history(entries: List(transcript.Entry)) -> Result(List(Row), String) {
  go(entries, dict.new(), 0, [])
}

fn go(
  entries: List(transcript.Entry),
  parts: Dict(#(String, Int), Int),
  index: Int,
  rows: List(Row),
) -> Result(List(Row), String) {
  case entries {
    [] -> Ok(list.reverse(rows))
    [entry, ..rest] ->
      case entry.source {
        None ->
          Error("history entry " <> int.to_string(index) <> " has no source")
        Some(transcript.SourceRef(session, seq)) -> {
          let key = #(session, seq)
          let part = result.unwrap(dict.get(parts, key), 0)
          let parts = dict.insert(parts, key, part + 1)
          go(rest, parts, index + 1, [Row(entry, part), ..rows])
        }
      }
  }
}
