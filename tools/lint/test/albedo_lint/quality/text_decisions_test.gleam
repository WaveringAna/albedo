//// Parses fixture modules to check the text decision rule: a value named like
//// an error or a message is not searched, matched against string literals or
//// compared to one, except in the modules `edges` lists.

import albedo_lint/index
import albedo_lint/rules/quality/text_decisions
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "src/albedo/session/fixture.gleam"

const strings = "import gleam/string\n"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Search, in each spelling, on a fact-named value.
  check(
    root,
    daemon,
    strings <> "pub fn a(reason: String) { string.contains(reason, \"x\") }",
    1,
  )
  check(
    root,
    daemon,
    strings
      <> "pub fn a(message: String) { string.starts_with(message, \"x\") }",
    1,
  )
  check(
    root,
    daemon,
    strings <> "pub fn a(error: String) { string.ends_with(error, \"x\") }",
    1,
  )
  check(
    root,
    daemon,
    strings <> "pub fn a(body: String) { body |> string.contains(\"x\") }",
    1,
  )
  check(
    root,
    daemon,
    "import gleam/string as s\npub fn a(detail: String) { s.contains(detail, \"x\") }",
    1,
  )
  check(
    root,
    daemon,
    strings <> "pub fn a(outcome) { string.contains(outcome.failure, \"x\") }",
    1,
  )

  // Literal case arms, and an equality with a literal.
  check(
    root,
    daemon,
    "pub fn a(reason: String) { case reason { \"gone\" -> 1\n _ -> 2 } }",
    1,
  )
  check(
    root,
    daemon,
    "pub fn a(x: Int, why: String) { case x, why { _, \"gone\" -> 1\n _, _ -> 2 } }",
    1,
  )
  check(root, daemon, "pub fn a(error: String) { error == \"enoent\" }", 1)
  check(root, daemon, "pub fn a(error: String) { \"enoent\" != error }", 1)

  // A value that holds a fact, an empty literal, and a variant arm decide
  // nothing from text.
  check(
    root,
    daemon,
    strings <> "pub fn a(line: String) { string.contains(line, \"x\") }",
    0,
  )
  check(root, daemon, "pub fn a(error: String) { error == \"\" }", 0)
  check(
    root,
    daemon,
    "pub fn a(reason: Result(Int, Int)) { case reason { Ok(_) -> 1\n Error(_) -> 2 } }",
    0,
  )
  check(
    root,
    daemon,
    "pub fn a(x: String) { case x { \"gone\" -> 1\n _ -> 2 } }",
    0,
  )

  // Modules that read outside text once are listed, and only `src` is checked.
  let source =
    strings <> "pub fn a(body: String) { string.contains(body, \"x\") }"
  check(root, "src/albedo_anthropic/refusal.gleam", source, 0)
  check(root, "src/albedo_gemini/stream.gleam", source, 0)
  check(root, "test/daemon/fixture_test.gleam", source, 0)
  check(root, "src/albedo_sdk/storage.gleam", source, 1)
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  check_at(root, path, source, count)
}

/// Check a source written at a path relative to the fixture root, then
/// remove it.
fn check_at(root: String, path: String, source: String, count: Int) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(text_decisions.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}
