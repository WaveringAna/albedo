//// Passages must keep every line at its own number, whatever the text, and
//// score words the way `albedo_passages.stems` spells them.

import albedo_property
import albedo_sdk/passages.{Passage}
import gleam/list
import gleam/string
import qcheck

pub fn passages_hold_every_line_at_its_number_test() -> Nil {
  use lines <- albedo_property.run(
    100,
    qcheck.generic_list(
      qcheck.generic_string(
        qcheck.codepoint_from_strings("a", [" ", "é", "🐈"]),
        qcheck.bounded_int(0, 400),
      ),
      qcheck.bounded_int(1, 40),
    ),
  )
  let cut = passages.cut(string.join(lines, "\n"))
  assert list.flat_map(cut, fn(passage) { passage.lines }) == lines
  list.fold(cut, 0, fn(line, passage) {
    assert passage.line == line
    line + list.length(passage.lines)
  })
  Nil
}

/// Each word matches the texts at these places alone.
pub fn words_match_as_the_question_stems_them_test() -> Nil {
  let texts = [
    "it timedOut while waiting", "HTTP 429 retries", "4291 bus, 5",
    "Jos\u{e9} said \u{201c}\u{c9}cole\u{201d}", "你在嗎？我來了。", "我用python寫",
    "ПРИВЕТ, мир",
  ]
  let passages = list.map(texts, fn(text) { Passage(0, [text]) })
  use #(word, at) <- list.each([
    #("timed", []),
    #("tim", [0]),
    #("wait", [0]),
    #("429", [1]),
    #("retri", [1]),
    #("http", [1]),
    #("5", [2]),
    #("josé", [3]),
    #("école", [3]),
    #("我來了", [4]),
    #("python", [5]),
    #("привет", [6]),
  ])
  let found =
    passages.relevance(passages, [word])
    |> list.index_map(fn(score, at) { #(score, at) })
    |> list.filter(fn(entry) { entry.0 >. 0.0 })
    |> list.map(fn(entry) { entry.1 })
  assert found == at as word
}
