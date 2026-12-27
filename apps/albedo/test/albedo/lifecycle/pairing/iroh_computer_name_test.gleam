//// An invitation shows the daemon's host name only when the app that reads
//// the invitation accepts it: 1 to 32 ASCII letters, digits, and hyphens.
//// Any other name is left out, never altered.

import albedo/http/iroh/iroh
import albedo_property
import gleam/list
import gleam/string
import qcheck

fn host() -> qcheck.Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("Z"),
      qcheck.return("7"),
      qcheck.return("-"),
      qcheck.return("abcdefgh"),
      qcheck.return("."),
      qcheck.return("_"),
      qcheck.return(" "),
      qcheck.return("é"),
      qcheck.return(":"),
      // Unicode format characters render as nothing, so a rule that skips
      // them would show a name that looks plain but is not.
      qcheck.return("\u{2066}"),
      qcheck.return("\u{200B}"),
      qcheck.return("\u{200D}"),
      qcheck.return("\u{00AD}"),
      qcheck.return("\u{FEFF}"),
    ])
  qcheck.generic_list(piece, qcheck.bounded_int(0, 12))
  |> qcheck.map(string.concat)
}

const plain = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"

pub fn only_a_plain_label_is_shown_test() -> Nil {
  albedo_property.run(2000, host(), fn(host) {
    let letters = string.to_graphemes(host)
    let accepted =
      letters != []
      && list.length(letters) <= 32
      && list.all(letters, string.contains(plain, _))
    let expected = case accepted {
      True -> host
      False -> ""
    }
    assert iroh.computer_name(host) == expected
  })
}

pub fn the_length_limit_is_32_characters_test() -> Nil {
  let name = fn(length) { string.concat(list.repeat("a", length)) }
  assert iroh.computer_name(name(32)) == name(32)
  assert iroh.computer_name(name(33)) == ""
}
