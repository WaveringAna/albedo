//// Kaomoji in assistant text, for the yearly wrapped's "kaomoji of the year".
//// A kaomoji is a short face between `(` and `)` (or their full-width forms,
//// or `ʕ` and `ʔ`) that holds at least one typical face symbol, such as
//// `(˶ᵔ ᵕ ᵔ˶)` or `ʕ•ᴥ•ʔ`, or a plain ASCII eye-mouth-eye face such as
//// `(^_^)`. Arms and sparkles written against it on either side, as in
//// `(ﾉ◕ヮ◕)ﾉ*:･ﾟ✧` or `ヽ(・ω・)ﾉ`, belong to it. Ordinary parenthesised
//// prose, function calls, and anything inside Markdown code are not faces.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option
import gleam/order
import gleam/result
import gleam/string

/// How many codepoints may sit between the brackets.
const longest_inner = 24

/// How many arm or sparkle codepoints may lead or trail a face.
const longest_left = 3

const longest_right = 6

/// How many different faces a tally keeps; a face first seen after that still
/// counts toward the total.
const most_faces = 20_000

/// Faces counted so far.
pub type Tally {
  Tally(counts: Dict(String, Int), total: Int)
}

pub fn new() -> Tally {
  Tally(dict.new(), 0)
}

/// `tally` with the faces of `text` counted.
pub fn add(tally: Tally, text: String) -> Tally {
  list.fold(faces(text), tally, fn(tally, face) {
    let Tally(counts, total) = tally
    case dict.has_key(counts, face) || dict.size(counts) < most_faces {
      True ->
        Tally(
          dict.upsert(counts, face, fn(count) { option.unwrap(count, 0) + 1 }),
          total + 1,
        )
      False -> Tally(counts, total + 1)
    }
  })
}

/// How many different faces the tally holds.
pub fn distinct(tally: Tally) -> Int {
  dict.size(tally.counts)
}

/// The `count` most used faces, most used first, then by text.
pub fn top(tally: Tally, count: Int) -> List(#(String, Int)) {
  dict.to_list(tally.counts)
  |> list.sort(fn(a, b) {
    int.compare(b.1, a.1) |> order.break_tie(string.compare(a.0, b.0))
  })
  |> list.take(count)
}

/// The faces in `text`, in order.
pub fn faces(text: String) -> List(String) {
  scan(<<text:utf8>>, Prose, [], []) |> list.reverse
}

/// Whether the scan is in prose or inside Markdown code, where nothing counts.
type Mode {
  Prose
  Inline
  Fenced
}

/// `recent` holds the last few codepoints of prose, newest first: what an
/// opening bracket follows.
fn scan(
  bits: BitArray,
  mode: Mode,
  recent: List(UtfCodepoint),
  found: List(String),
) -> List(String) {
  case bits {
    <<"```":utf8, rest:bytes>> -> scan(rest, fence(mode), [], found)
    <<"`":utf8, rest:bytes>> -> scan(rest, tick(mode), [], found)
    <<"\n":utf8, rest:bytes>> -> scan(rest, line(mode), [], found)
    <<point:utf8_codepoint, rest:bytes>> ->
      step(point, rest, mode, recent, found)
    <<_, rest:bytes>> -> scan(rest, mode, [], found)
    _ -> found
  }
}

fn fence(mode: Mode) -> Mode {
  case mode {
    Fenced -> Prose
    _ -> Fenced
  }
}

fn tick(mode: Mode) -> Mode {
  case mode {
    Prose -> Inline
    Inline -> Prose
    Fenced -> Fenced
  }
}

fn line(mode: Mode) -> Mode {
  case mode {
    Inline -> Prose
    mode -> mode
  }
}

/// One codepoint: the opening bracket of a face, read whole, or a codepoint
/// to remember.
fn step(
  point: UtfCodepoint,
  rest: BitArray,
  mode: Mode,
  recent: List(UtfCodepoint),
  found: List(String),
) -> List(String) {
  let code = string.utf_codepoint_to_int(point)
  let read = case mode == Prose && is_opener(code) && opens_face(recent) {
    True -> face(rest, code)
    False -> Error(Nil)
  }
  case read {
    Ok(#(body, after)) ->
      scan(after, mode, [], [text(arms(recent, []), point, body), ..found])
    Error(Nil) -> scan(rest, mode, remember(point, recent), found)
  }
}

/// A face's text, without the invisible joiners written inside it.
fn text(
  left: List(UtfCodepoint),
  open: UtfCodepoint,
  body: List(UtfCodepoint),
) -> String {
  list.append(left, [open, ..body])
  |> list.filter(fn(point) { !is_joiner(string.utf_codepoint_to_int(point)) })
  |> string.from_utf_codepoints
}

fn remember(
  point: UtfCodepoint,
  recent: List(UtfCodepoint),
) -> List(UtfCodepoint) {
  [point, ..list.take(recent, longest_left)]
}

/// An opening bracket starts a face only after a space, punctuation, an arm,
/// or the start of a line: `call(x)` is code.
fn opens_face(recent: List(UtfCodepoint)) -> Bool {
  case recent {
    [] -> True
    [previous, ..] -> !is_word(string.utf_codepoint_to_int(previous))
  }
}

/// The arms just before an opening bracket, in text order.
fn arms(
  recent: List(UtfCodepoint),
  taken: List(UtfCodepoint),
) -> List(UtfCodepoint) {
  case recent {
    [point, ..rest] ->
      case
        list.length(taken) < longest_left
        && is_left_arm(string.utf_codepoint_to_int(point))
      {
        True -> arms(rest, [point, ..taken])
        False -> taken
      }
    [] -> taken
  }
}

/// The rest of a face whose opening bracket is `open`: its inner codepoints,
/// the closing bracket and any trailing arms, with the text after them.
fn face(
  bits: BitArray,
  open: Int,
) -> Result(#(List(UtfCodepoint), BitArray), Nil) {
  use #(body, close, after) <- result.try(inner(bits, open, [], 0))
  use <- bool.guard(
    !is_face(list.map(body, string.utf_codepoint_to_int)),
    Error(Nil),
  )
  let #(right, after) = trailing(after, [], 0)
  Ok(#(list.flatten([body, [close], right]), after))
}

fn inner(
  bits: BitArray,
  open: Int,
  taken: List(UtfCodepoint),
  count: Int,
) -> Result(#(List(UtfCodepoint), UtfCodepoint, BitArray), Nil) {
  case bits {
    <<point:utf8_codepoint, rest:bytes>> -> {
      let code = string.utf_codepoint_to_int(point)
      let stops = is_opener(code) || code == 0x0A || count >= longest_inner
      case closes(open, code), stops {
        True, _ -> Ok(#(list.reverse(taken), point, rest))
        False, True -> Error(Nil)
        False, False -> inner(rest, open, [point, ..taken], count + 1)
      }
    }
    _ -> Error(Nil)
  }
}

fn trailing(
  bits: BitArray,
  taken: List(UtfCodepoint),
  count: Int,
) -> #(List(UtfCodepoint), BitArray) {
  case bits {
    <<point:utf8_codepoint, rest:bytes>> -> {
      let code = string.utf_codepoint_to_int(point)
      // ASCII marks such as `*` or `:` only continue a decoration already
      // begun, so a colon after a face in prose stays prose.
      let decorates =
        is_right_arm(code)
        || { count > 0 && is_ascii_sparkle(code) }
        || { count == 0 && code == 0x2F }
      case count < longest_right && decorates {
        True -> trailing(rest, [point, ..taken], count + 1)
        False -> #(list.reverse(taken), bits)
      }
    }
    _ -> #(list.reverse(taken), bits)
  }
}

/// Whether `body`, the codepoints between the brackets, is a face: no
/// digits, quotes, backslashes or words, at least two visible codepoints,
/// and a face symbol or an ASCII eye-mouth-eye.
fn is_face(body: List(Int)) -> Bool {
  let visible = list.filter(body, fn(code) { !is_blank(code) })
  list.length(visible) >= 2
  && !list.any(body, is_forbidden)
  && !has_word(body)
  && { list.any(body, is_face_symbol) || is_ascii_face(visible) }
}

/// A Latin letter next to another is a word; a lone `o`, `x` or `T` can be
/// an eye or a mouth.
fn has_word(body: List(Int)) -> Bool {
  case body {
    [a, b, ..rest] ->
      { is_latin(a) && is_latin(b) }
      || { is_latin(a) && !is_eye_letter(a) }
      || has_word([b, ..rest])
    [a] -> is_latin(a) && !is_eye_letter(a)
    [] -> False
  }
}

fn is_ascii_face(visible: List(Int)) -> Bool {
  case visible {
    [left, mouth, right] ->
      is_ascii_eye(left) && is_ascii_mouth(mouth) && is_ascii_eye(right)
    _ -> False
  }
}

fn is_ascii_eye(code: Int) -> Bool {
  string.contains("^>T;-=oO@x*<.", from_code(code))
}

fn is_ascii_mouth(code: Int) -> Bool {
  string.contains("_-o~vw", from_code(code))
}

fn is_eye_letter(code: Int) -> Bool {
  string.contains("oOxXTuUvVw", from_code(code))
}

fn from_code(code: Int) -> String {
  case string.utf_codepoint(code) {
    Ok(point) -> string.from_utf_codepoints([point])
    Error(Nil) -> ""
  }
}

fn is_latin(code: Int) -> Bool {
  { code >= 0x41 && code <= 0x5A } || { code >= 0x61 && code <= 0x7A }
}

fn is_word(code: Int) -> Bool {
  is_latin(code) || { code >= 0x30 && code <= 0x39 } || code == 0x5F
}

/// Invisible joiners some writers put between a face's symbols, which would
/// otherwise make one face count as two.
fn is_joiner(code: Int) -> Bool {
  code == 0x2060 || code == 0x200B
}

fn is_blank(code: Int) -> Bool {
  code == 0x20 || code == 0x3000 || code == 0x2060 || code == 0xFE0F
}

/// Digits, quotes, backslashes and separators belong to code and prose, and
/// Hiragana and CJK ideographs to Japanese prose in parentheses. The small
/// `っ` is a hand.
fn is_forbidden(code: Int) -> Bool {
  { code >= 0x30 && code <= 0x39 }
  || string.contains("\"\\,:$%&#[]{}|!?", from_code(code))
  || { code >= 0x3040 && code <= 0x309F && code != 0x3063 }
  || { code >= 0x4E00 && code <= 0x9FFF }
}

fn is_opener(code: Int) -> Bool {
  code == 0x28 || code == 0xFF08 || code == 0x0295
}

fn closes(open: Int, code: Int) -> Bool {
  case open {
    0x0295 -> code == 0x0294
    _ -> code == 0x29 || code == 0xFF09
  }
}

fn is_face_symbol(code: Int) -> Bool {
  string.contains(face_symbols, from_code(code))
  // Combining accents over an eye, as in `•̀` and `'̀`.
  || { code >= 0x0300 && code <= 0x036F }
}

/// Eyes, mouths, cheeks and hands that rarely appear in parentheses
/// otherwise.
const face_symbols =
  "・･•◕ᵔᴥω▽∀ヮ˘ᵕ‿ᴗ°□ಠ˶˃˂≧≦◡⊙╥﹏ᐛﾟд︿ˆᗜ‸◞◟ㅂ｀´＾｡꒳ᴖ˵ˬ⁄ε³っςง٩۶◔◉◠⌒╯╰ಥꈍˊˋᗒᗕㅅ⩊▿♡✿ー￣∇〃ಡʘᵒʖ∩ᓀᓂ˙⌓﹃⸝⸜ﾉノ；＿ᴖ≖ᵗ"

fn is_left_arm(code: Int) -> Bool {
  string.contains("ヽ＼\\٩ᕦ┌ʅ⊂๑੭୧ლ⸜┐˖✧☆♡✿⁽〜", from_code(code))
}

fn is_right_arm(code: Int) -> Bool {
  string.contains("ノﾉ۶وᕤ┘ʃ⊃ง੭୨✧✨☆★♡♥❤♪♫✿ﾟ･｡・✩⋆˚⁾⸝┐ゞﾞ〜︵⌒⁎", from_code(code))
}

fn is_ascii_sparkle(code: Int) -> Bool {
  string.contains("*:+~/.", from_code(code))
}
