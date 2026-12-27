//// The memory journal against a model of append-only day files with a byte
//// cap, over generated entries of many sizes on a few days. Catches an
//// overflowing entry that is written in part, or that hides or rewrites the
//// entries before it, a cap counted in characters instead of bytes, entries
//// run together without their line, and a malformed date that opens a file.
//// The journal is files under the test's isolated home, so no daemon is
//// needed; the e2e scenario keeps the Python binding into a new session.

import albedo_ext_memory/files
import albedo_property
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import qcheck

const cap = 1_048_576

type Note {
  Note(date: String, text: String)
}

fn note_generator() -> qcheck.Generator(Note) {
  let pick = fn(values: List(a)) {
    let assert [first, ..rest] = list.map(values, qcheck.return)
    qcheck.from_generators(first, rest)
  }
  use date <- qcheck.bind(
    pick(["2026-11-19", "2026-11-19", "2026-11-19\n", "2026-1-19"]),
  )
  // Sizes around the cap, so a day fills after a few entries and one more
  // byte decides; a multibyte character makes bytes and characters differ.
  use size <- qcheck.bind(
    pick([
      0, 1, 300_000, 524_286, 524_287, 524_288, 1_048_573, 1_048_574, 1_048_575,
      1_048_576,
    ]),
  )
  use ending <- qcheck.map(pick(["", "\n", "é", "é"]))
  Note(date, string.repeat("x", size) <> ending)
}

fn day(date: String) -> String {
  string.remove_suffix(date, "\n")
}

fn valid(date: String) -> Bool {
  list.contains(["2026-11-18", "2026-11-19"], day(date))
}

/// The day file after `note`, or `Error` when the journal must refuse it and
/// leave the file as it was.
fn model(
  days: Dict(String, String),
  note: Note,
) -> Result(Dict(String, String), Nil) {
  case valid(note.date) {
    False -> Error(Nil)
    True -> {
      let before = dict.get(days, day(note.date)) |> unwrap("")
      let gap = case before {
        "" -> ""
        _ -> "\n"
      }
      let after = before <> gap <> trim_newlines(note.text) <> "\n"
      case string.code_unit_size(after) > cap {
        True -> Error(Nil)
        False -> Ok(dict.insert(days, day(note.date), after))
      }
    }
  }
}

fn trim_newlines(text: String) -> String {
  case string.ends_with(text, "\n") {
    True -> trim_newlines(string.drop_end(text, 1))
    False -> text
  }
}

fn unwrap(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

/// The journal files `documents` reads back for `workspace`.
fn journals(workspace: String) -> Dict(String, String) {
  let assert Ok(#(documents, cut)) = files.documents([workspace])
  cut |> should.be_false
  list.filter_map(documents, fn(document) {
    let #(_, relative, text) = document
    case string.split_once(relative, "journal/") {
      Ok(#(_, name)) -> Ok(#(string.remove_suffix(name, ".md"), text))
      Error(Nil) -> Error(Nil)
    }
  })
  |> dict.from_list
}

pub fn the_journal_appends_whole_entries_up_to_its_cap_test() -> Nil {
  use notes <- albedo_property.run(
    60,
    qcheck.generic_list(note_generator(), qcheck.bounded_int(1, 6)),
  )
  let workspace =
    "/tmp/journal-model-" <> int.to_string(int.random(1_000_000_000_000))
  list.fold(notes, dict.new(), fn(days, note) {
    let written = files.journal(workspace, note.date, note.text)
    let days = case model(days, note), written {
      Ok(days), Ok(_) -> days
      Error(Nil), Error(_) -> days
      expected, _ ->
        panic as {
          "the journal and its model disagree on accepting "
          <> int.to_string(string.code_unit_size(note.text))
          <> " bytes for "
          <> string.inspect(note.date)
          <> case expected {
            Ok(_) -> ": the model accepts it"
            Error(Nil) -> ": the model refuses it"
          }
        }
    }
    journals(workspace) |> should.equal(days)
    days
  })
  Nil
}

/// A day file may reach exactly 1 MiB, counted in bytes, and not one byte
/// more.
pub fn a_day_fills_to_exactly_its_cap_test() -> Nil {
  let workspace = "/tmp/journal-cap"
  // Two bytes of é, one of the newline the entry ends with.
  let assert Error(_) =
    files.journal(workspace, "2026-11-18", string.repeat("x", cap - 2) <> "é")
  let assert Ok(_) =
    files.journal(workspace, "2026-11-18", string.repeat("x", cap - 3) <> "é")
  let assert Error(_) = files.journal(workspace, "2026-11-18", "")
  let assert Ok(_) =
    files.journal(workspace, "2026-11-17", string.repeat("x", cap / 2 - 1))
  let assert Ok(_) =
    files.journal(workspace, "2026-11-17", string.repeat("x", cap / 2 - 2))
  journals(workspace)
  |> dict.map_values(fn(_, text) { string.code_unit_size(text) })
  |> should.equal(dict.from_list([#("2026-11-17", cap), #("2026-11-18", cap)]))
}
