//// The note about a changed prompt lets the model work out the current prompt
//// from the one it was sent.
////
//// Defects: a changed line that is not told, told as kept, or told out of
//// order; a note as long as the prompt for a one-line change.

import albedo/agent/context/prompt_changes.{Added, Kept, Removed}
import albedo_property
import albedo_sdk/context_block.{ContextBlock}
import gleam/int
import gleam/list
import gleam/string
import qcheck

fn lines_generator() -> qcheck.Generator(List(String)) {
  // Few distinct lines, so texts share many and repeat them.
  qcheck.generic_list(
    qcheck.bounded_int(0, 5)
      |> qcheck.map(fn(n) { "line " <> int.to_string(n) }),
    qcheck.bounded_int(0, 14),
  )
}

/// The length of the longest common subsequence, by trying everything.
fn longest_shared(old: List(String), new: List(String)) -> Int {
  case old, new {
    [], _ | _, [] -> 0
    [a, ..old_rest], [b, ..new_rest] if a == b ->
      1 + longest_shared(old_rest, new_rest)
    [_, ..old_rest], [_, ..new_rest] ->
      int.max(longest_shared(old_rest, new), longest_shared(old, new_rest))
  }
}

pub fn a_comparison_holds_both_texts_and_shares_the_most_test() -> Nil {
  use #(old, new) <- albedo_property.run(
    300,
    qcheck.tuple2(lines_generator(), lines_generator()),
  )
  let assert Ok(lines) = prompt_changes.compare(old, new)
  let kept_old =
    list.filter_map(lines, fn(line) {
      case line {
        Kept(text) | Removed(text) -> Ok(text)
        Added(_) -> Error(Nil)
      }
    })
  let kept_new =
    list.filter_map(lines, fn(line) {
      case line {
        Kept(text) | Added(text) -> Ok(text)
        Removed(_) -> Error(Nil)
      }
    })
  assert kept_old == old
  assert kept_new == new
  let shared =
    list.count(lines, fn(line) {
      case line {
        Kept(_) -> True
        Added(_) | Removed(_) -> False
      }
    })
  assert shared == longest_shared(old, new)
}

fn long_text(prefix: String) -> String {
  list.repeat(Nil, 500)
  |> list.index_map(fn(_, at) { prefix <> " " <> int.to_string(at) })
  |> string.join("\n")
}

pub fn one_added_line_is_told_by_itself_test() -> Nil {
  let text = long_text("rule")
  let changed = string.replace(text, "rule 250\n", "rule 250\na new rule\n")
  let blocks = fn(body) { [ContextBlock("instructions", body)] }
  let note =
    prompt_changes.describe(#(text, blocks(text)), #(text, blocks(changed)))
  assert string.contains(note, "  rule 250\n+ a new rule")
  assert string.contains(note, "instructions context")
  assert string.length(note) < 200
}

pub fn a_rewritten_text_is_quoted_whole_test() -> Nil {
  let new = long_text("other")
  let note = prompt_changes.describe(#(long_text("rule"), []), #(new, []))
  assert string.contains(note, new)
  assert string.length(note) < string.length(new) + 200
}

pub fn blocks_that_come_and_go_are_told_test() -> Nil {
  let note =
    prompt_changes.describe(
      #("same", [ContextBlock("mcp", "old servers")]),
      #("same", [ContextBlock("skills", "new catalog")]),
    )
  assert string.contains(
    note,
    "<extension-context name=\"skills\">\nnew catalog\n</extension-context>",
  )
  assert string.contains(note, "mcp context no longer applies")
  assert !string.contains(note, "old servers")
  assert prompt_changes.describe(#("same", []), #("same", [])) == ""
}
