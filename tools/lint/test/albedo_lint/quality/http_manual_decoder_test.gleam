//// Parser-based tests for `albedo_http_manual_decoder`.

import albedo_lint/index
import albedo_lint/rules/quality/http_manual_decoder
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

const allowlisted = "apps/albedo/src/albedo/http/transfer/http_transfers.gleam"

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

  let direct_body =
    "import albedo_sdk/http_api\npub fn read(req) {\n  http_api.json_body(req)\n}\n"
  let aliased_bytes =
    "import albedo_sdk/http_api as sdk_http_api\npub fn read(bytes) {\n  sdk_http_api.strict_json_bytes(bytes)\n}\n"
  let unqualified =
    "import albedo_sdk/http_api.{json_body}\npub fn read(req) {\n  json_body(req)\n}\n"
  let unqualified_alias =
    "import albedo_sdk/http_api.{strict_json_bytes as parse}\npub fn read(bytes) {\n  parse(bytes)\n}\n"
  let safe =
    "import albedo_sdk/http_api as sdk_http_api\npub fn read(req, dec) {\n  sdk_http_api.schema_body(req, dec)\n}\n"
  let other_module =
    "import other as http_api\npub fn read(req) {\n  http_api.json_body(req)\n}\n"

  // Violations in new or nested daemon HTTP modules.
  check(root, new_handler, direct_body, 1)
  check(root, nested_handler, direct_body, 1)
  check(root, new_handler, aliased_bytes, 1)
  check(root, new_handler, unqualified, 1)
  check(root, new_handler, unqualified_alias, 1)

  // Generated schema_body and unrelated modules pass.
  check(root, new_handler, safe, 0)
  check(root, new_handler, other_module, 0)

  // An edge module may read the raw body.
  check(root, allowlisted, direct_body, 0)

  // Modules outside `albedo/http/` and test files are outside scope.
  check(root, non_http_daemon, direct_body, 0)
  check(root, sdk_file, aliased_bytes, 0)
  check(root, ext_file, direct_body, 0)
  check(root, http_test, direct_body, 0)

  // Twins in allowlisted modules, non-HTTP modules, or test/ never mask a
  // finding in a non-allowlisted `albedo/http/` module.
  check_twin(root, allowlisted, new_handler, direct_body, 1)
  check_twin(root, non_http_daemon, new_handler, direct_body, 1)
  check_twin(root, http_test, new_handler, direct_body, 1)

  // Allowlist staleness checks.
  stale_edge_checks(root, direct_body, safe)
}

fn stale_edge_checks(root: String, direct: String, safe: String) -> Nil {
  write_file(root, allowlisted, direct)
  let active_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_manual_decoder.stale_edges(indexed, [
      #("albedo/http/transfer/http_transfers", "manifest syntax check"),
    ])
  }
  assert_problems("active edge", active_problems, [])

  write_file(root, allowlisted, safe)
  let stale_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_manual_decoder.stale_edges(indexed, [
      #("albedo/http/transfer/http_transfers", "migrated handler"),
    ])
  }
  assert_problems("stale edge", stale_problems, [
    http_manual_decoder.StaleEdge("albedo/http/transfer/http_transfers"),
  ])

  write_file(root, allowlisted, "pub fn broken( {\n")
  let parse_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    http_manual_decoder.stale_edges(indexed, [
      #("albedo/http/transfer/http_transfers", "broken handler"),
    ])
  }
  assert_problems("parse error edge", parse_problems, [
    http_manual_decoder.ParseError(allowlisted),
  ])

  let assert Ok(_) = simplifile.delete(root <> "/" <> allowlisted)
  Nil
}

fn assert_problems(
  label: String,
  actual: List(http_manual_decoder.EdgeProblem),
  expected: List(http_manual_decoder.EdgeProblem),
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
      panic as "unexpected http_manual_decoder stale_edges result"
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
    rule.run_on_module(http_manual_decoder.rule(indexed), module, source)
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
