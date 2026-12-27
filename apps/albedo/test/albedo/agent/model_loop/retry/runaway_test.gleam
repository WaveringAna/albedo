//// Noticing a stream that repeats itself (`runaway.add`), and keeping one copy
//// of what it repeated (`runaway.trim`).
////
//// Defects: a loop missed because of its unit's length, where its text was
//// split, or what came before it; a loop noticed too late; and ordinary long
//// writing taken for a loop; what came before the loop lost with it, or a
//// character cut in half.

import albedo/agent/model_loop/runaway
import albedo_property
import albedo_sdk/settings
import gleam/int
import gleam/list
import gleam/string
import qcheck

const limit = 2048

/// The bytes read when the watch first noticed a loop, or -1.
fn noticed_at(chunks: List(String)) -> Int {
  let #(_, _, at) =
    list.fold(chunks, #(runaway.empty, 0, -1), fn(state, chunk) {
      let #(tail, read, at) = state
      let #(tail, looping) = runaway.add(tail, chunk, limit)
      let read = read + string.code_unit_size(chunk)
      case looping && at < 0 {
        True -> #(tail, read, read)
        False -> #(tail, read, at)
      }
    })
  at
}

fn chunked(text: String, size: Int) -> List(String) {
  string.to_graphemes(text)
  |> list.sized_chunk(size)
  |> list.map(string.concat)
}

pub fn a_loop_is_noticed_soon_after_it_fills_the_limit_test() -> Nil {
  let generator =
    qcheck.tuple3(
      qcheck.bounded_int(1, 64),
      qcheck.bounded_int(1, 100),
      qcheck.bounded_int(0, 3000),
    )
  use #(unit, chunk, before) <- albedo_property.run(100, generator)
  let unit = string.repeat("x", unit - 1) <> "."
  let before = prose(before)
  let loop = string.repeat(unit, 4000 / string.code_unit_size(unit))
  let at = noticed_at(chunked(before <> loop, chunk))
  let start = string.code_unit_size(before)
  assert at >= limit
  assert at <= start + limit + 64 + chunk
}

/// Text that never repeats for long: a count.
fn prose(size: Int) -> String {
  list.repeat(Nil, size / 5)
  |> list.index_map(fn(_, index) { int.to_string(index) <> ", " })
  |> string.concat
  |> string.slice(0, size)
}

pub fn long_writing_is_not_a_loop_test() -> Nil {
  assert noticed_at(chunked(prose(20_000), 7)) == -1
  // The longest table rule in this repository's own pages is 689 bytes.
  let table = "| a | b |\n|" <> string.repeat("-", 700) <> "|---|\n"
  let page = table <> prose(3000) <> table <> prose(3000)
  assert noticed_at(chunked(page, 7)) == -1
}

pub fn a_trimmed_loop_keeps_its_first_copy_and_what_came_before_test() -> Nil {
  let generator =
    qcheck.tuple3(
      qcheck.from_generators(qcheck.return("."), [
        qcheck.return("."),
        qcheck.return(".\n\n"),
        qcheck.return("…\n"),
        qcheck.return("ok. go. "),
      ]),
      qcheck.bounded_int(0, 3000),
      qcheck.bounded_int(0, 7),
    )
  use #(unit, before, over) <- albedo_property.run(100, generator)
  let before = prose(before) <> "é"
  let copies = limit / string.code_unit_size(unit) + 1 + over
  let text = before <> string.repeat(unit, copies)
  assert runaway.trim(text, settings.Limited(limit)) == before <> unit
  assert runaway.trim(text, settings.Unlimited) == text
}

pub fn a_loop_that_starts_inside_a_character_keeps_it_whole_test() -> Nil {
  // The last two bytes of U+2EA6 are those of U+2026.
  let text = "\u{1026}" <> string.repeat("\u{2026}", 1000)
  assert runaway.trim(text, settings.Limited(limit)) == "\u{1026}\u{2026}"
}

pub fn writing_that_does_not_loop_is_not_trimmed_test() -> Nil {
  let short = prose(3000) <> string.repeat(".", limit - 1)
  let ended = string.repeat(".", 3000) <> " right, the cell."
  list.each(["", prose(5000), short, ended], fn(text) {
    assert runaway.trim(text, settings.Limited(limit)) == text
  })
}
