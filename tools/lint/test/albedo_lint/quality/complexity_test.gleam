//// Parser-based tests for `albedo_function_complexity` and
//// `albedo_module_complexity`.

import albedo_lint/rules/quality/complexity
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule

pub fn main() -> Nil {
  let _ = argv.load().arguments
  run()
}

pub fn run() -> Nil {
  // Straight-line function has complexity 1 and 0 decision points.
  assert_fn_score("pub fn plain(x: Int) -> Int { x + 1 }\n", 1)
  assert_mod_score("pub fn plain(x: Int) -> Int { x + 1 }\n", 0)

  // Single-clause destructuring case adds 0 decision points.
  assert_fn_score(
    "pub fn unwrap(x: #(Int, Int)) -> Int { case x { #(a, _) -> a } }\n",
    1,
  )

  // Two-clause case adds 1; && and || add 1 each.
  assert_fn_score(
    "pub fn check(a: Bool, b: Bool, c: Bool) -> Int { case a && b || c { True -> 1 False -> 0 } }\n",
    4,
  )

  // Guards add +1 plus boolean operators inside the guard.
  assert_fn_score(
    "pub fn guarded(x: Int) -> Int { case x { n if n > 0 && n < 10 -> n _ -> 0 } }\n",
    4,
  )

  // Exhaustive flat leaf-only case (3+ arms, no guards, 0 inner decisions)
  // counts as +1 regardless of arm count.
  let flat_arms =
    range_descending(20, [])
    |> list.map(fn(n) { "  " <> int.to_string(n) <> " -> " <> int.to_string(n) })
    |> string.join("\n")
  let flat_source =
    "pub fn lookup(x: Int) -> Int {\n  case x {\n"
    <> flat_arms
    <> "\n  _ -> 0\n  }\n}\n"
  assert_fn_score(flat_source, 2)
  assert_fn_errors(flat_source, 0)

  // Adding a branch inside one arm disqualifies the case from flat lookup
  // status and charges all clauses + the nested branch.
  let mixed_source =
    "pub fn mixed(x: Int, flag: Bool) -> Int {\n  case x {\n"
    <> flat_arms
    <> "\n  _ -> case flag { True -> 1 False -> 0 }\n  }\n}\n"
  assert_fn_score(mixed_source, 22)
  assert_fn_errors(mixed_source, 1)

  // Decision points inside closures, assert / let assert messages, bit-string
  // sizes, and record updates are all counted.
  assert_fn_score(
    "pub fn hidden(a: Bool, b: Bool, c: Bool, d: Bool) -> Bool {\n  let f = fn() { a && b }\n  let assert True = a as case c { True -> \"y\" False -> \"n\" }\n  assert d as case b { True -> \"y\" False -> \"n\" }\n  f()\n}\n",
    4,
  )

  assert_fn_score(
    "pub fn packed(box, flag, other) {
      let next = Box(..box, ready: flag && other)
      <<next.value:size(case flag { True -> 8 False -> 16 })>>
    }",
    3,
  )

  // Boundary: complexity 10 passes, complexity 11 fails.
  assert_fn_errors(boolean_chain(9), 0)
  assert_fn_errors(boolean_chain(10), 1)

  // Module complexity sums decision points across functions and does not
  // penalize zero-branch helpers.
  let helpers =
    range_descending(120, [])
    |> list.map(fn(n) {
      "fn helper_" <> int.to_string(n) <> "(x: Int) -> Int { x }\n"
    })
    |> string.concat
  assert_mod_score(helpers, 0)
  assert_mod_errors(helpers, 0)

  // Boundary: 100 decision points across functions passes; 101 fails.
  assert_mod_errors(module_with_decisions(100), 0)
  assert_mod_errors(module_with_decisions(101), 1)
}

fn range_descending(n: Int, acc: List(Int)) -> List(Int) {
  case n <= 0 {
    True -> acc
    False -> range_descending(n - 1, [n, ..acc])
  }
}

fn boolean_chain(operators: Int) -> String {
  let expr =
    list.repeat("flag", operators + 1)
    |> string.join(" && ")
  "pub fn chain(flag: Bool) -> Bool { " <> expr <> " }\n"
}

fn module_with_decisions(total_decisions: Int) -> String {
  module_with_decisions_loop(total_decisions, 0, [])
  |> list.reverse
  |> string.concat
}

fn module_with_decisions_loop(
  remaining: Int,
  index: Int,
  acc: List(String),
) -> List(String) {
  case remaining <= 0 {
    True -> acc
    False -> {
      let chunk = int.min(remaining, 8)
      let expr = list.repeat("flag", chunk + 1) |> string.join(" && ")
      let fn_src =
        "fn part_"
        <> int.to_string(index)
        <> "(flag: Bool) -> Bool { "
        <> expr
        <> " }\n"
      module_with_decisions_loop(remaining - chunk, index + 1, [fn_src, ..acc])
    }
  }
}

fn assert_fn_score(source: String, expected: Int) -> Nil {
  let assert Ok(module) = glance.module(source)
  let assert [first, ..] = module.functions
  let actual = complexity.function_complexity(first.definition.body)
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        "expected function complexity "
        <> int.to_string(expected)
        <> ", got "
        <> int.to_string(actual)
        <> " for:\n"
        <> source,
      )
      panic as "unexpected function complexity"
    }
  }
}

fn assert_mod_score(source: String, expected: Int) -> Nil {
  let assert Ok(module) = glance.module(source)
  let actual = complexity.module_complexity(module)
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        "expected module complexity "
        <> int.to_string(expected)
        <> ", got "
        <> int.to_string(actual),
      )
      panic as "unexpected module complexity"
    }
  }
}

fn assert_fn_errors(source: String, expected_count: Int) -> Nil {
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(complexity.function_rule(rule.Error), module, source)
  case list.length(errors) == expected_count {
    True -> Nil
    False -> {
      io.println_error(
        "expected "
        <> int.to_string(expected_count)
        <> " function complexity errors, got "
        <> int.to_string(list.length(errors))
        <> " for:\n"
        <> source,
      )
      panic as "unexpected function complexity errors"
    }
  }
}

fn assert_mod_errors(source: String, expected_count: Int) -> Nil {
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(complexity.module_rule(rule.Error), module, source)
  case list.length(errors) == expected_count {
    True -> Nil
    False -> {
      io.println_error(
        "expected "
        <> int.to_string(expected_count)
        <> " module complexity errors, got "
        <> int.to_string(list.length(errors)),
      )
      panic as "unexpected module complexity errors"
    }
  }
}
