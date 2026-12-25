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

pub fn words_match_as_the_question_stems_them_test() -> Nil {
  let texts = [
    "it timedOut while waiting", "HTTP 429 retries", "nothing", "4291 bus, 5",
  ]
  let scores = fn(word) {
    passages.relevance(list.map(texts, fn(text) { Passage(0, [text]) }), [word])
    |> list.map(fn(score) { score >. 0.0 })
  }
  assert scores("timed") == [False, False, False, False]
  assert scores("tim") == [True, False, False, False]
  assert scores("wait") == [True, False, False, False]
  assert scores("429") == [False, True, False, False]
  assert scores("retri") == [False, True, False, False]
  assert scores("http") == [False, True, False, False]
  assert scores("5") == [False, False, False, True]
}

pub fn words_of_any_alphabet_match_test() -> Nil {
  let texts = [
    "Jos\u{e9} said \u{201c}\u{c9}cole\u{201d}", "你在嗎？我來了。", "我用python寫",
    "ПРИВЕТ, мир",
  ]
  let scores = fn(word) {
    passages.relevance(list.map(texts, fn(text) { Passage(0, [text]) }), [word])
    |> list.map(fn(score) { score >. 0.0 })
  }
  assert scores("josé") == [True, False, False, False]
  assert scores("école") == [True, False, False, False]
  assert scores("我來了") == [False, True, False, False]
  assert scores("python") == [False, False, True, False]
  assert scores("привет") == [False, False, False, True]
}
