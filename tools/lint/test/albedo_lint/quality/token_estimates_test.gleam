//// Parses fixture modules to check the token estimate rule: a length divided
//// by the bytes a token holds, or an `estimate_*` function, belongs in
//// `albedo_model/size`.

import albedo_lint/index
import albedo_lint/rules/quality/token_estimates
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "src/albedo/session/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // A length divided by 3 or 4, bare, in a block, through a conversion, or
  // by a float.
  check(root, daemon, "pub fn a(t: String) { string.byte_size(t) / 4 }", 1)
  check(root, daemon, "pub fn a(t: String) { string.code_unit_size(t) / 4 }", 1)
  check(
    root,
    daemon,
    "pub fn a(t: String) { { string.byte_size(t) + 3 } / 4 }",
    1,
  )
  check(root, daemon, "pub fn a(t: String) { scalars.length(t) / 3 }", 1)
  check(root, daemon, "pub fn a(t: List(Int)) { list.length(t) / 4 * 3 }", 1)
  check(
    root,
    daemon,
    "pub fn a(t: String) { int.to_float(string.byte_size(t)) /. 4.0 }",
    1,
  )

  // Other arithmetic, and other divisors, are not estimates.
  check(root, daemon, "pub fn a(t: String) { string.byte_size(t) / 2 }", 0)
  check(root, daemon, "pub fn a(n: Int) { n / 4 }", 0)
  check(root, daemon, "pub fn a(t: String) { string.byte_size(t) * 4 }", 0)
  check(
    root,
    daemon,
    "pub fn a(n: Int, t: String) { n / string.byte_size(t) }",
    0,
  )

  // An `estimate_` function, public or not.
  check(root, daemon, "fn estimate_text(t: String) { 1 }", 1)
  check(root, daemon, "pub fn estimate_inputs() { 1 }", 1)
  check(root, daemon, "pub fn measure_text(t: String) { 1 }", 0)

  // Only the owner is exempt, and only `src` is checked.
  let source = "pub fn estimate_text(t: String) { string.byte_size(t) / 4 }"
  check(root, "packages/albedo_model/src/albedo_model/size.gleam", source, 0)
  check(root, "src/albedo/assembly/composition/size.gleam", source, 2)
  check(root, "src/albedo_sdk/compaction.gleam", source, 2)
  check(root, "src/albedo_ext_lcm/core.gleam", source, 2)
  check(root, "src/albedo_ext_persistent_agent/extension.gleam", source, 2)
  check(
    root,
    "apps/albedo/test/albedo/assembly/composition/size_test.gleam",
    source,
    0,
  )
  check(root, "src/albedo/agent/model_loop/loop.gleam", source, 2)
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
  let errors = rule.run_on_module(token_estimates.rule(indexed), module, source)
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
