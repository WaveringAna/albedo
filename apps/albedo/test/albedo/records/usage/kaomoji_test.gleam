//// The kaomoji recognizer behind the wrapped's "kaomoji of the year", built
//// from faces and look-alikes found in a real home's assistant messages.
//// Catches a face missed or cut short of its arms, parenthesised prose,
//// code, keys or numbers read as a face, a face inside Markdown code counted,
//// and a tally that orders or counts wrongly.

import albedo/records/usage/kaomoji
import albedo_property
import gleam/list
import gleam/string
import qcheck

/// Faces as they were written, each standing alone in a sentence.
const faces = [
  "(・ω・)", "(｡･ω･｡)", "(｡•̀ᴗ-)✧", "(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧", "(´• ω •`)", "(๑•̀ㅂ•́)و✧",
  "(˶ᵔ ᵕ ᵔ˶)", "ʕ•ᴥ•ʔ", "(=^･ω･^=)", "(っ˘ω˘ς )", "(ง •̀_•́)ง", "ヽ(・ω・)ﾉ", "(^_^)",
  "(T_T)", "(⁄ ⁄•⁄ω⁄•⁄ ⁄)", "( ˘ᵕ˘ )", "(・_・;)", "(；・∀・)", "(＾▽＾)", "(ˊᗜˋ*)",
  "(ᵔᴥᵔ)", "(◕‿◕)", "(｀・ω・´)", "(ﾉ´ヮ`)ﾉ*:･ﾟ", "( •̀ ω •́ )✧", "(˶ˆᗜˆ˵)", "(╥﹏╥)",
  "(ง'̀-'́)ง", "(´；ω；`)", "(￣ー￣)",
]

/// Parenthesised text from the same messages that is not a face.
const prose = [
  "(\"\\n\", \"⏎\")", "(\"ℹ pass\", \"ℹ fail\")", "(1–10000)",
  "(page,\"changes ·\")", "(spec §6.6)", "(⌘K)", "(' · ')", "('×')", "(…)",
  "(←)", "(−)", "(Alt+↑)", "(thought…)", "(≈ war-and-peace count)",
  "(lines 801–end)", "(before → after)", "(°C)", "(♡)", "(x)", "(ms|µs|s)",
  "(⌥0)", "(rail→accent-soft 60%)", "(\"✖\")", "(a quiet 'loading…' desc)",
  "(ラーメン屋)", "(日本語)",
]

pub fn each_face_is_found_whole_test() -> Nil {
  list.each(faces, fn(face) {
    assert kaomoji.faces("all done " <> face <> " see you soon") == [face]
  })
}

pub fn parenthesised_prose_is_no_face_test() -> Nil {
  list.each(prose, fn(text) {
    assert kaomoji.faces("we read " <> text <> " here") == []
  })
}

/// A face right after a word is a call; in Markdown code it is code.
pub fn code_holds_no_face_test() -> Nil {
  assert kaomoji.faces("call f(・ω・) now") == []
  assert kaomoji.faces("run `print(\"(・ω・)\")` and `x = (^_^)`") == []
  assert kaomoji.faces("```\nprint((・ω・))\n(^_^)\n```\nthen (・ω・)")
    == [
      "(・ω・)",
    ]
}

/// Word joiners between a face's symbols do not make it another face.
pub fn joined_faces_count_as_the_plain_face_test() -> Nil {
  assert kaomoji.faces("hi (\u{2060}◕\u{2060}‿\u{2060}◕\u{2060})") == ["(◕‿◕)"]
}

/// The tally counts every face and keeps the most used first, ties by text.
pub fn the_tally_keeps_the_most_used_first_test() -> Nil {
  let tally =
    kaomoji.new()
    |> kaomoji.add("hi (・ω・) and ʕ•ᴥ•ʔ")
    |> kaomoji.add("again ʕ•ᴥ•ʔ (^_^) ʕ•ᴥ•ʔ")
    |> kaomoji.add("no faces (here)")
  assert tally.total == 5
  assert kaomoji.distinct(tally) == 3
  assert kaomoji.top(tally, 2) == [#("ʕ•ᴥ•ʔ", 3), #("(^_^)", 1)]
}

/// Words, look-alikes and faces in any order: exactly the faces are found,
/// in order.
pub fn faces_among_prose_are_found_in_order_test() -> Nil {
  let words = ["the", "cache", "f(x)", "a,b", "→", "(note)", "1–2", "ok."]
  let token =
    qcheck.from_generators(
      qcheck.map(pick(words), fn(word) { #(word, False) }),
      [
        qcheck.map(pick(prose), fn(text) { #(text, False) }),
        qcheck.map(pick(faces), fn(face) { #(face, True) }),
      ],
    )
  use tokens <- albedo_property.run(
    200,
    qcheck.generic_list(token, qcheck.bounded_int(0, 12)),
  )
  let text = list.map(tokens, fn(token) { token.0 }) |> string.join(" ")
  let expected =
    list.filter_map(tokens, fn(token) {
      case token.1 {
        True -> Ok(token.0)
        False -> Error(Nil)
      }
    })
  assert kaomoji.faces(text) == expected
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}
