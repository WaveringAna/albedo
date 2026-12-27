//// Spoiler masking: the paired delimiters Discord hides, the escapes that make
//// a pipe literal, and the shapes a message can put them in.

import albedo_ext_discord/messages/spoilers
import albedo_property
import gleam/int
import gleam/list
import gleam/string
import qcheck.{type Generator}

pub fn a_paired_spoiler_becomes_the_marker_test() -> Nil {
  assert spoilers.hide("before ||secret|| after") == "before [spoiler] after"
  assert spoilers.hide("||a|| and ||b||") == "[spoiler] and [spoiler]"
  assert spoilers.hide("||one\ntwo\nthree||") == "[spoiler]"
  assert spoilers.hide("||  ||") == "[spoiler]"
  assert spoilers.hide("||a||\n||b||") == "[spoiler]\n[spoiler]"
  assert spoilers.hide("no spoilers here") == "no spoilers here"
  assert spoilers.hide("") == ""
}

pub fn an_escaped_delimiter_stays_literal_test() -> Nil {
  assert spoilers.hide("\\||not hidden\\||") == "\\||not hidden\\||"
  assert spoilers.hide("||a\\|b||") == "[spoiler]"
  // The first backslash escapes the second, so the pair still hides.
  assert spoilers.hide("\\\\||secret||") == "\\\\[spoiler]"
  assert spoilers.hide("a \\| b") == "a \\| b"
}

pub fn a_delimiter_that_never_pairs_stays_as_written_test() -> Nil {
  assert spoilers.hide("an ||unpaired secret") == "an ||unpaired secret"
  assert spoilers.hide("||a|") == "||a|"
  assert spoilers.hide("|a||") == "|a||"
  assert spoilers.hide("a || b") == "a || b"
  assert spoilers.hide("||a||b||c") == "[spoiler]b||c"
}

pub fn a_run_of_pipes_holds_one_delimiter_per_pair_test() -> Nil {
  assert spoilers.hide("||||") == "[spoiler]"
  assert spoilers.hide("a||||b") == "a[spoiler]b"
  assert spoilers.hide("||a||||b||") == "[spoiler][spoiler]"
  assert spoilers.hide("|||a||") == "[spoiler]"
  assert spoilers.hide("a | b") == "a | b"
}

pub fn a_long_message_is_masked_whole_test() -> Nil {
  let filler = string.repeat("quiet text | ", 10_000)
  assert spoilers.hide(filler <> "||secret||") == filler <> "[spoiler]"
  assert spoilers.hide(string.repeat("x", 100_000) <> "||a||b")
    == string.repeat("x", 100_000) <> "[spoiler]b"
}

pub fn text_without_a_delimiter_is_unchanged_test() -> Nil {
  use bare <- albedo_property.run(200, ordinary_text())
  assert spoilers.hide(bare) == bare
}

pub fn any_message_is_masked_the_same_way_twice_test() -> Nil {
  use text <- albedo_property.run(500, message())
  let once = spoilers.hide(text)
  assert spoilers.hide(once) == once
}

pub fn text_between_paired_delimiters_never_reaches_the_output_test() -> Nil {
  use parts <- albedo_property.run(300, qcheck.list_from(part()))
  let #(message, secrets) = paired(parts, 0, "", [])
  let shown = spoilers.hide(message)
  assert list.all(secrets, fn(secret) { !string.contains(shown, secret) })
}

/// A message a person could type: `|`, its escapes, and enough ordinary text
/// between them for runs, pairs, and stray pipes to meet.
fn message() -> Generator(String) {
  qcheck.string_from(
    qcheck.from_weighted_generators(#(6, ordinary_codepoint()), [
      #(3, codepoint("|")),
      #(2, codepoint("\\")),
    ]),
  )
}

fn ordinary_text() -> Generator(String) {
  qcheck.string_from(ordinary_codepoint())
}

fn ordinary_codepoint() -> Generator(UtfCodepoint) {
  qcheck.from_generators(codepoint("a"), [
    codepoint("b"),
    codepoint(" "),
    codepoint("\n"),
    codepoint("é"),
  ])
}

fn codepoint(text: String) -> Generator(UtfCodepoint) {
  let assert [codepoint] = string.to_utf_codepoints(text)
  qcheck.return(codepoint)
}

/// Whether a part is hidden, and what it says. The text avoids the delimiters,
/// so a part cannot change how the pairs around it close.
fn part() -> Generator(#(Bool, String)) {
  qcheck.map2(
    qcheck.from_generators(qcheck.return(True), [qcheck.return(False)]),
    qcheck.string_from(
      qcheck.codepoint_from_strings("a", ["b", "c", " ", "\n"]),
    ),
    fn(hidden, text) { #(hidden, text) },
  )
}

/// The parts as Discord would see them, with each secret named apart from the
/// text that stays visible.
fn paired(
  parts: List(#(Bool, String)),
  index: Int,
  message: String,
  secrets: List(String),
) -> #(String, List(String)) {
  case parts {
    [] -> #(message, secrets)
    [#(hidden, text), ..rest] ->
      case hidden {
        True -> {
          let secret = "secret" <> int.to_string(index) <> "." <> text
          paired(rest, index + 1, message <> "||" <> secret <> "||", [
            secret,
            ..secrets
          ])
        }
        False ->
          paired(
            rest,
            index + 1,
            message <> "shown" <> int.to_string(index) <> "." <> text,
            secrets,
          )
      }
  }
}
