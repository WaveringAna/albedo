//// Session names are one display-safe line of at most 4096 Unicode scalars.
////
//// Defects: a control or invisible character left in a name, whitespace not
//// folded, a cut that splits by graphemes (dropping a long run of combining
//// marks) or by bytes, and a cleaned name that cleans differently a second
//// time. The rule is the documentation of `clean_name`.

import albedo/records/storage/sessions/session_configuration
import albedo_bytes/scalars
import albedo_property
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

pub fn names_mask_controls_and_limit_scalars_without_splitting_marks_test() -> Nil {
  assert session_configuration.clean_name(
      " a\u{0000}\u{0085}\u{00AD}\u{200B}\u{200E}\u{2028}\u{2060}\u{FEFF} b ",
    )
    == Some("a b")
  let text = "x" <> string.repeat("\u{0301}", 5000)
  let assert Some(clean) = session_configuration.clean_name(text)
  assert clean == "x" <> string.repeat("\u{0301}", 4095)
}

/// Controls, invisibles, line and paragraph separators, and whitespace.
const unsafe = [
  "\u{0000}", "\u{0007}", "\u{001B}", "\u{007F}", "\u{0085}", "\u{00AD}",
  "\u{200B}", "\u{200E}", "\u{2028}", "\u{2029}", "\u{2060}", "\u{FEFF}", "\n",
  "\t", "\r",
]

fn name() -> Generator(String) {
  let piece =
    qcheck.from_weighted_generators(
      #(
        6,
        qcheck.from_generators(qcheck.return("a"), [
          qcheck.return("é"),
          qcheck.return("日"),
          qcheck.return("😀"),
          qcheck.return("\u{0301}"),
          qcheck.return(" "),
        ]),
      ),
      [
        #(
          2,
          qcheck.from_generators(
            qcheck.return("\u{0000}"),
            list.map(unsafe, qcheck.return),
          ),
        ),
        #(1, qcheck.map(qcheck.bounded_int(1000, 5000), string.repeat("é", _))),
        // A space at the cut.
        #(
          1,
          qcheck.map(qcheck.bounded_int(4090, 4100), fn(n) {
            string.repeat("a", n) <> " b"
          }),
        ),
        #(
          1,
          qcheck.map(qcheck.bounded_int(1000, 5000), string.repeat(
            "\u{0301}",
            _,
          )),
        ),
      ],
    )
  qcheck.generic_list(piece, qcheck.bounded_int(0, 12))
  |> qcheck.map(string.concat)
}

pub fn clean_names_are_safe_bounded_and_stable_test() -> Nil {
  use raw <- albedo_property.run(300, name())
  case session_configuration.clean_name(raw) {
    None -> Nil
    Some(clean) -> {
      assert clean != ""
      assert scalars.length(clean) <= 4096
      assert !list.any(unsafe, string.contains(clean, _))
      assert !string.contains(clean, "  ")
      assert string.trim(clean) == clean
      // Cleaning is a projection.
      assert session_configuration.clean_name(clean) == Some(clean)
    }
  }
}
