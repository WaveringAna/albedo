//// What a changed system prompt says differently from the one a session still
//// sends, for the note that tells the model. The model holds the sent prompt,
//// so only the lines that differ are quoted.

import albedo_bytes/scalars
import albedo_sdk/context_block.{type ContextBlock, ContextBlock}
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// One line of a comparison: in both texts, only in the old, or only in the new.
pub type Line {
  Kept(String)
  Removed(String)
  Added(String)
}

/// Every difference between two prompts, given as their instructions and
/// context blocks, or `""` when their texts are the same.
pub fn describe(
  sent: #(String, List(ContextBlock)),
  current: #(String, List(ContextBlock)),
) -> String {
  let #(sent, old) = #(sent.0, bodies(sent.1))
  let #(instructions, new) = #(current.0, bodies(current.1))
  let blocks =
    list.map(new, fn(block) {
      case list.key_find(old, block.0) {
        Ok(body) ->
          changed(block.0 <> " context", body, block.1, wrapped(block.0, _))
        Error(Nil) ->
          Some("New " <> block.0 <> " context:\n" <> wrapped(block.0, block.1))
      }
    })
  let gone =
    list.filter(old, fn(block) { list.key_find(new, block.0) == Error(Nil) })
    |> list.map(fn(block) {
      Some("The " <> block.0 <> " context no longer applies.")
    })
  let instructions =
    changed("system instructions", sent, instructions, fn(text) { text })
  [instructions, ..blocks]
  |> list.append(gone)
  |> option.values
  |> string.join("\n\n")
}

/// Context keeps its tag wherever it is quoted: it marks text that extensions
/// and servers supply as data.
fn wrapped(name: String, body: String) -> String {
  context_block.render(ContextBlock(name, body))
}

/// Each name once, with the bodies it carries joined in order.
fn bodies(context: List(ContextBlock)) -> List(#(String, String)) {
  list.map(context, fn(block) { block.name })
  |> list.unique
  |> list.map(fn(name) {
    let bodies =
      list.filter(context, fn(block) { block.name == name })
      |> list.map(fn(block) { block.body })
    #(name, string.join(bodies, "\n\n"))
  })
}

fn changed(
  what: String,
  old: String,
  new: String,
  shown: fn(String) -> String,
) -> Option(String) {
  use <- bool.guard(when: old == new, return: None)
  let whole = "The " <> what <> " now read in full:\n" <> shown(new)
  case compare(string.split(old, "\n"), string.split(new, "\n")) {
    Error(Nil) -> Some(whole)
    Ok(lines) -> {
      let quoted =
        "Changed lines of the "
        <> what
        <> ", - for removed and + for added:\n"
        <> shown(quote(lines))
      case string.code_unit_size(quoted) < string.code_unit_size(whole) {
        True -> Some(quoted)
        False -> Some(whole)
      }
    }
  }
}

/// How much of an unchanged or removed line is quoted: enough to find it in the
/// prompt the model holds.
const locator = 120

/// The changed lines, each run after the unchanged line it follows.
fn quote(lines: List(Line)) -> String {
  list.fold(lines, #([], None), fn(acc, line) {
    let #(quoted, before) = acc
    case line, before {
      Kept(text), _ -> #(quoted, Some(text))
      Removed(text), _ -> #(["- " <> cut(text), ..placed(quoted, before)], None)
      Added(text), _ -> #(["+ " <> text, ..placed(quoted, before)], None)
    }
  }).0
  |> list.reverse
  |> string.join("\n")
}

fn placed(quoted: List(String), before: Option(String)) -> List(String) {
  case before {
    None -> quoted
    Some(text) -> ["  " <> cut(text), ..quoted]
  }
}

fn cut(text: String) -> String {
  use <- bool.guard(when: scalars.length(text) <= locator, return: text)
  scalars.take(text, locator) <> "…"
}

/// Differing lines past which a comparison is given up: its cost grows with
/// their square, and a text that changed so much is as short quoted whole.
const max_edits = 400

/// A path through the comparison: how many old lines it has used, what is left
/// of both texts, and its lines so far, newest first.
type Path =
  #(Int, List(String), List(String), List(Line))

/// The shortest way from `old` to `new` by removing and adding lines (Myers'
/// greedy algorithm), or an error past `max_edits`.
pub fn compare(
  old: List(String),
  new: List(String),
) -> Result(List(Line), Nil) {
  search(0, [#(0, old, new, [])])
}

fn search(edits: Int, paths: List(Path)) -> Result(List(Line), Nil) {
  use <- bool.guard(when: edits > max_edits, return: Error(Nil))
  case diagonals(int.negate(edits), edits, paths, []) {
    Ok(lines) -> Ok(list.reverse(lines))
    Error(paths) -> search(edits + 1, paths)
  }
}

/// Extends every path by one edit and then by the lines both texts share.
/// Answers the finished path's lines, or the paths to go on from.
fn diagonals(
  diagonal: Int,
  edits: Int,
  paths: List(Path),
  extended: List(Path),
) -> Result(List(Line), List(Path)) {
  use <- bool.lazy_guard(when: diagonal > edits, return: fn() {
    Error(list.reverse(extended))
  })
  let #(path, rest) = case paths {
    [path] if edits == 0 -> #(path, [])
    [path, ..] if diagonal == 0 - edits -> #(remove(path), paths)
    [path] -> #(add(path), [])
    [left, right, ..rest] ->
      case left.0 > right.0 {
        True -> #(add(left), [right, ..rest])
        False -> #(remove(right), [right, ..rest])
      }
    [] -> #(#(0, [], [], []), [])
  }
  case shared(path) {
    #(_, [], [], lines) -> Ok(lines)
    path -> diagonals(diagonal + 2, edits, rest, [path, ..extended])
  }
}

fn remove(path: Path) -> Path {
  case path {
    #(used, [line, ..old], new, lines) -> #(used + 1, old, new, [
      Removed(line),
      ..lines
    ])
    #(used, [], new, lines) -> #(used + 1, [], new, lines)
  }
}

fn add(path: Path) -> Path {
  case path {
    #(used, old, [line, ..new], lines) -> #(used, old, new, [
      Added(line),
      ..lines
    ])
    #(_, _, [], _) -> path
  }
}

fn shared(path: Path) -> Path {
  case path {
    #(used, [a, ..old], [b, ..new], lines) if a == b ->
      shared(#(used + 1, old, new, [Kept(a), ..lines]))
    _ -> path
  }
}
