//// Parser-based tests for `albedo_test_sleep`.

import albedo_lint/index
import albedo_lint/rules/quality/test_sleep
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const app_test = "apps/albedo/test/albedo/sleep_fixture_test.gleam"

const pkg_test = "packages/albedo_http/test/albedo_http/sleep_fixture_test.gleam"

const ext_test = "extensions/demo/test/albedo_ext_demo/sleep_fixture_test.gleam"

const root_test = "test/sleep_fixture_test.gleam"

const app_src = "apps/albedo/src/albedo/sleep_fixture.gleam"

const tool_test = "tools/lint/test/albedo_lint/sleep_fixture_test.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_http", "albedo_http"),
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
    "import gleam/erlang/process\npub fn wait_test() -> Nil {\n  process.sleep(50)\n}\n"
  let piped =
    "import gleam/erlang/process\npub fn wait_test() -> Nil {\n  50 |> process.sleep\n}\n"
  let value_ref =
    "import gleam/erlang/process\npub const sleeper = process.sleep\n"
  let aliased =
    "import gleam/erlang/process as proc\npub fn wait_test() -> Nil {\n  proc.sleep(50)\n}\n"
  let unqualified =
    "import gleam/erlang/process.{sleep}\npub fn wait_test() -> Nil {\n  sleep(50)\n}\n"
  let unqualified_alias =
    "import gleam/erlang/process.{sleep as pause}\npub fn wait_test() -> Nil {\n  pause(50)\n}\n"
  let sleep_forever =
    "import gleam/erlang/process\npub fn idle_test() -> Nil {\n  process.sleep_forever()\n}\n"
  let other_module =
    "import other as process\npub fn wait_test() -> Nil {\n  process.sleep(50)\n}\n"

  // Violations in apps, packages, extensions, and top-level test directories.
  check(root, app_test, direct, 1)
  check(root, pkg_test, direct, 1)
  check(root, ext_test, direct, 1)
  check(root, root_test, direct, 1)
  check(root, app_test, piped, 1)
  check(root, app_test, value_ref, 1)
  check(root, app_test, aliased, 1)
  check(root, app_test, unqualified, 1)
  check(root, app_test, unqualified_alias, 1)

  // `process.sleep_forever` and unrelated modules pass.
  check(root, app_test, sleep_forever, 0)
  check(root, app_test, other_module, 0)

  // Source modules and tooling tests are outside `albedo_test_sleep`'s scope.
  check(root, app_src, direct, 0)
  check(root, tool_test, direct, 0)

  // A twin in `src/` never hides a test finding.
  check_twin(root, app_src, app_test, direct, 1)
}

fn check_twin(
  root: String,
  twin_path: String,
  test_path: String,
  source: String,
  count: Int,
) -> Nil {
  write_file(root, twin_path, source)
  check(root, test_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  write_file(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(test_sleep.rule(indexed), module, source)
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
