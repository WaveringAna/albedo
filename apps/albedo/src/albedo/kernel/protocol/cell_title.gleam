//// Shared python cell title extraction used by the daemon progress scanner and the python tool.

import albedo_bytes/scalars
import gleam/bool
import gleam/option.{type Option, None, Some}
import gleam/string

/// Cleans a first line into a title: if it starts with '#', strips leading '#'
/// and spaces and trims surrounding whitespace.
pub fn clean_title(line: String) -> String {
  use <- bool.guard(when: !string.starts_with(line, "#"), return: line)
  strip_hashes(line) |> string.trim
}

/// Recursively drops leading '#' characters.
fn strip_hashes(text: String) -> String {
  use <- bool.guard(when: !string.starts_with(text, "#"), return: text)
  strip_hashes(scalars.drop(text, 1))
}

/// Finds the first non-blank line of source code and extracts its title.
fn line_title(source: String) -> Option(String) {
  first_non_blank(string.split(source, "\n"))
  |> option.map(clean_title)
  |> option.then(fn(title) {
    case title {
      "" -> None
      _ -> Some(title)
    }
  })
}

fn first_non_blank(lines: List(String)) -> Option(String) {
  case lines {
    [] -> None
    [raw, ..rest] -> {
      let line = string.trim(raw)
      case line {
        "" -> first_non_blank(rest)
        _ -> Some(line)
      }
    }
  }
}

/// The cell's title comment or first nonempty code line, cut to 120 graphemes.
pub fn first_line(source: String) -> String {
  line_title(source)
  |> option.unwrap("")
  |> scalars.take(120)
}
