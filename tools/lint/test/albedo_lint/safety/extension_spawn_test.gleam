//// Parser-based tests for `albedo_extension_spawn`.

import albedo_lint/index
import albedo_lint/rules/safety/extension_spawn
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

const library = "packages/albedo_lcm/src/albedo_lcm/fixture.gleam"

const daemon = "apps/albedo/src/albedo/session/fixture.gleam"

const sdk = "packages/albedo_sdk/src/albedo_sdk/network_context.gleam"

const other_pkg = "packages/albedo_process/src/albedo_process/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check `albedo_extension_spawn` against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_lcm", "albedo_lcm"),
      #("packages/albedo_process", "albedo_process"),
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

  let spawn_src =
    "import gleam/erlang/process\npub fn go() { process.spawn(fn() { Nil }) }\n"
  let unlinked_src =
    "import gleam/erlang/process\npub fn go() { process.spawn_unlinked(fn() { Nil }) }\n"

  // Violations in extension and shared library source modules.
  check(root, ext, spawn_src, 1)
  check(root, ext, unlinked_src, 1)
  check(root, library, spawn_src, 1)
  check(root, library, unlinked_src, 1)

  // Aliased imports and value references (including constants).
  let aliased =
    "import gleam/erlang/process as p\npub const ref = p.spawn\npub fn go() { p.spawn_unlinked }\n"
  check(root, ext, aliased, 2)

  // Unqualified imports of spawn / spawn_unlinked (including aliased values).
  let unqualified =
    "import gleam/erlang/process.{spawn, spawn_unlinked as su}\npub fn go() { Nil }\n"
  check(root, ext, unqualified, 2)

  // Discarded alias ignores qualified access from another module named process.
  let discarded =
    "import gleam/erlang/process as _\nimport other as process\npub fn go() { process.spawn(fn() { Nil }) }\n"
  check(root, ext, discarded, 0)

  // Safe network_context.spawn / spawn_unlinked and other process functions are allowed.
  let safe =
    "import albedo_sdk/network_context\nimport gleam/erlang/process\npub fn go() {\n  let _ = process.self()\n  let _ = network_context.spawn(fn() { Nil })\n  network_context.spawn_unlinked(fn() { Nil })\n}\n"
  check(root, ext, safe, 0)
  check(root, library, safe, 0)

  // Non-extension, non-library modules (daemon, SDK, other packages) and tests
  // are outside scope.
  check(root, daemon, spawn_src, 0)
  check(root, sdk, spawn_src, 0)
  check(root, sdk, unlinked_src, 0)
  check(root, other_pkg, unlinked_src, 0)
  check(root, "extensions/demo/test/demo_test.gleam", spawn_src, 0)
  check(root, "packages/albedo_lcm/test/lcm_test.gleam", unlinked_src, 0)

  // A twin in test/ or daemon/SDK never hides a finding in an extension or
  // shared library.
  check_twin(root, daemon, ext, spawn_src, 1)
  check_twin(root, sdk, library, unlinked_src, 1)
  check_twin(
    root,
    "extensions/demo/test/demo_twin_test.gleam",
    ext,
    spawn_src,
    1,
  )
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
  let errors = rule.run_on_module(extension_spawn.rule(indexed), module, source)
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
