//// Parser-based tests for `albedo_http_json_object`.

import albedo_lint/index
import albedo_lint/rules/quality/http_json_object
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const new_handler = "apps/albedo/src/albedo/http/http_new_endpoint.gleam"

const nested_handler = "apps/albedo/src/albedo/http/sub/handler.gleam"

const allowlisted =
  "apps/albedo/src/albedo/http/connections/http_terminals.gleam"

const non_http_daemon = "apps/albedo/src/albedo/session/fixture.gleam"

const sdk_file = "packages/albedo_sdk/src/albedo_sdk/fixture.gleam"

const ext_file = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

const http_test = "apps/albedo/test/albedo/http/http_new_endpoint_test.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_sdk", "albedo_sdk"),
      #("extensions/demo", "albedo_ext_demo"),
    ],
    fn(project) {
      write_file(
        root,
        project.0 <> "/gleam.toml",
        "name = \"" <> project.1 <> "\"\n",
      )
    },
  )

  let direct =
    "import gleam/json\npub fn reply() -> json.Json {\n  json.object([#(\"ok\", json.bool(True))])\n}\n"
  let piped =
    "import gleam/json\npub fn reply() -> json.Json {\n  [#(\"ok\", json.bool(True))] |> json.object\n}\n"
  let value_ref = "import gleam/json\npub const encode = json.object\n"
  let aliased =
    "import gleam/json as j\npub fn reply() -> j.Json {\n  j.object([#(\"ok\", j.bool(True))])\n}\n"
  let unqualified =
    "import gleam/json.{object}\npub fn reply() {\n  object([])\n}\n"
  let unqualified_alias =
    "import gleam/json.{object as obj}\npub fn reply() {\n  obj([])\n}\n"
  let safe =
    "import gleam/json\npub fn reply() -> json.Json {\n  json.string(\"ok\")\n}\n"
  let other_module =
    "import other as json\npub fn reply() {\n  json.object([])\n}\n"

  // Violations in new or nested daemon HTTP modules.
  check(root, new_handler, direct, 1)
  check(root, nested_handler, direct, 1)
  check(root, new_handler, piped, 1)
  check(root, new_handler, value_ref, 1)
  check(root, new_handler, aliased, 1)
  check(root, new_handler, unqualified, 1)
  check(root, new_handler, unqualified_alias, 1)

  // Non-object JSON and unrelated modules pass.
  check(root, new_handler, safe, 0)
  check(root, new_handler, other_module, 0)

  // A WebSocket control frame may use a direct object.
  check(root, allowlisted, direct, 0)

  // Modules outside `albedo/http/` and test files are outside scope.
  check(root, non_http_daemon, direct, 0)
  check(root, sdk_file, direct, 0)
  check(root, ext_file, direct, 0)
  check(root, http_test, direct, 0)

  // Twins in allowlisted modules, non-HTTP modules, or test/ never mask a
  // finding in a non-allowlisted `albedo/http/` module.
  check_twin(root, allowlisted, new_handler, direct, 1)
  check_twin(root, non_http_daemon, new_handler, direct, 1)
  check_twin(root, http_test, new_handler, direct, 1)

  // Allowlist staleness checks.
  stale_edge_checks(root, direct, safe)
}

fn stale_edge_checks(root: String, direct: String, safe: String) -> Nil {
  write_file(root, allowlisted, direct)
  let active_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_json_object.stale_edges(indexed, [
      #("albedo/http/connections/http_terminals", "terminal control frame"),
    ])
  }
  assert_problems("active edge", active_problems, [])

  write_file(root, allowlisted, safe)
  let stale_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_json_object.stale_edges(indexed, [
      #("albedo/http/connections/http_terminals", "migrated handler"),
    ])
  }
  assert_problems("stale edge", stale_problems, [
    http_json_object.StaleEdge("albedo/http/connections/http_terminals"),
  ])

  write_file(root, allowlisted, "pub fn broken( {\n")
  let parse_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_json_object.stale_edges(indexed, [
      #("albedo/http/connections/http_terminals", "broken handler"),
    ])
  }
  assert_problems("parse error edge", parse_problems, [
    http_json_object.ParseError(allowlisted),
  ])

  let assert Ok(_) = simplifile.delete(root <> "/" <> allowlisted)
  Nil
}

fn assert_problems(
  label: String,
  actual: List(http_json_object.EdgeProblem),
  expected: List(http_json_object.EdgeProblem),
) -> Nil {
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        label
        <> ": expected "
        <> string.inspect(expected)
        <> ", got "
        <> string.inspect(actual),
      )
      panic as "unexpected http_json_object stale_edges result"
    }
  }
}

fn check_twin(
  root: String,
  twin_path: String,
  src_path: String,
  source: String,
  count: Int,
) -> Nil {
  write_file(root, twin_path, source)
  check(root, src_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  write_file(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(http_json_object.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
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

fn write_file(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
