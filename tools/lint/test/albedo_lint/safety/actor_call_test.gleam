//// Parser-based tests for `albedo_actor_call`.

import albedo_lint/index
import albedo_lint/rules/safety/actor_call
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "apps/albedo/src/albedo/session/fixture.gleam"

const sdk = "packages/albedo_sdk/src/albedo_sdk/fixture.gleam"

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

const owner = "packages/albedo_process/src/albedo_process/actor_call.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check `albedo_actor_call` against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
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

  let actor_call_src =
    "import gleam/otp/actor\npub fn go(s) { actor.call(s, 5000, fn(r) { r }) }\n"
  let actor_forever_src =
    "import gleam/otp/actor\npub fn go(s) { actor.call_forever(s, fn(r) { r }) }\n"
  let process_call_src =
    "import gleam/erlang/process\npub fn go(s) { process.call(s, 5000, fn(r) { r }) }\n"
  let process_forever_src =
    "import gleam/erlang/process\npub fn go(s) { process.call_forever(s, fn(r) { r }) }\n"

  // Qualified calls in daemon, SDK, and extension source modules.
  check(root, daemon, actor_call_src, 1)
  check(root, daemon, actor_forever_src, 1)
  check(root, sdk, process_call_src, 1)
  check(root, ext, process_forever_src, 1)

  // Aliased imports and value references (including inside constants).
  let aliased_actor =
    "import gleam/otp/actor as a\npub const ref = a.call\npub fn go() { a.call_forever }\n"
  let aliased_process =
    "import gleam/erlang/process as p\npub fn go() { #(p.call, p.call_forever) }\n"
  check(root, daemon, aliased_actor, 2)
  check(root, daemon, aliased_process, 2)

  // Unqualified imports of call / call_forever (including aliased values).
  let unqualified_actor =
    "import gleam/otp/actor.{call, call_forever as cf}\npub fn go() { Nil }\n"
  let unqualified_process =
    "import gleam/erlang/process.{call as c, call_forever}\npub fn go() { Nil }\n"
  check(root, daemon, unqualified_actor, 2)
  check(root, daemon, unqualified_process, 2)

  // Discarded alias ignores qualified access but still flags unqualified imports.
  let discarded =
    "import gleam/erlang/process as _\nimport other as process\npub fn go(s) { process.call(s) }\n"
  check(root, daemon, discarded, 0)

  // Safe alternatives and other functions on actor/process are allowed.
  let safe =
    "import albedo_process/actor_call\nimport gleam/erlang/process\nimport gleam/otp/actor\npub fn go(s) {\n  let _ = actor.send(s, Nil)\n  let _ = process.send(s, Nil)\n  actor_call.try_call(s, 5000, fn(r) { r })\n}\n"
  check(root, daemon, safe, 0)

  // Owner module is exempt.
  check(root, owner, process_call_src, 0)
  check(root, owner, actor_call_src, 0)

  // Top-level tests are exempt, and a twin in test/ or the owner never hides
  // a non-exempt src/ finding.
  check(root, "apps/albedo/test/albedo/call_test.gleam", actor_call_src, 0)
  check_twin(root, owner, daemon, process_call_src, 1)
  check_twin(
    root,
    "apps/albedo/test/albedo/call_twin_test.gleam",
    daemon,
    actor_call_src,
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
  let errors = rule.run_on_module(actor_call.rule(indexed), module, source)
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
