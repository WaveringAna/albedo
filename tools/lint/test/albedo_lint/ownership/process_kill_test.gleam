//// Parser-based tests for `albedo_process_kill`.

import albedo_lint/index
import albedo_lint/rules/ownership/process_kill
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

  let direct =
    "import gleam/erlang/process\npub fn stop(pid: process.Pid) -> Nil {\n  process.kill(pid)\n}\n"
  let piped =
    "import gleam/erlang/process\npub fn stop(pid: process.Pid) -> Nil {\n  pid |> process.kill\n}\n"
  let value_ref =
    "import gleam/erlang/process\npub const killer = process.kill\n"
  let aliased =
    "import gleam/erlang/process as proc\npub fn stop(pid: proc.Pid) -> Nil {\n  proc.kill(pid)\n}\n"
  let unqualified =
    "import gleam/erlang/process.{type Pid, kill}\npub fn stop(pid: Pid) -> Nil {\n  kill(pid)\n}\n"
  let unqualified_alias =
    "import gleam/erlang/process.{type Pid, kill as terminate}\npub fn stop(pid: Pid) -> Nil {\n  terminate(pid)\n}\n"
  let safe =
    "import albedo_process\nimport gleam/erlang/process.{type Pid}\npub fn stop(pid: Pid) -> Nil {\n  albedo_process.unlink_and_kill(pid)\n}\n"
  let other_module =
    "import other as process\npub fn stop(pid) {\n  process.kill(pid)\n}\n"

  // Violations in daemon, SDK, extension, and forms of referencing process.kill.
  check(root, daemon, direct, 1)
  check(root, sdk, direct, 1)
  check(root, ext, direct, 1)
  check(root, daemon, piped, 1)
  check(root, daemon, value_ref, 1)
  check(root, daemon, aliased, 1)
  check(root, daemon, unqualified, 1)
  check(root, daemon, unqualified_alias, 1)

  // Safe helper and unrelated module pass.
  check(root, daemon, safe, 0)
  check(root, daemon, other_module, 0)

  // Owner package (`albedo_process` and `albedo_process/*`) is exempt.
  let owner = "packages/albedo_process/src/albedo_process.gleam"
  let owner_sub = "packages/albedo_process/src/albedo_process/within.gleam"
  check(root, owner, direct, 0)
  check(root, owner_sub, direct, 0)

  // Audited same-tier edge is exempt.
  let edge = "packages/albedo_http/src/albedo_http/pool.gleam"
  check(root, edge, direct, 0)

  // Test files are exempt, and twins in owner, edge, or test/ never mask src/.
  check(root, "apps/albedo/test/albedo/kill_test.gleam", direct, 0)
  check_twin(root, owner, daemon, direct, 1)
  check_twin(root, edge, daemon, direct, 1)
  check_twin(
    root,
    "apps/albedo/test/albedo/kill_twin_test.gleam",
    daemon,
    direct,
    1,
  )

  // Allowlist staleness checks.
  stale_edge_checks(root, direct, safe)
}

fn stale_edge_checks(root: String, direct: String, safe: String) -> Nil {
  let edge_path = "packages/albedo_http/src/albedo_http/pool.gleam"
  write_file(root, edge_path, direct)
  let active_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    process_kill.stale_edges(indexed, [#("albedo_http/pool", "live edge")])
  }
  assert_problems("active edge", active_problems, [])

  write_file(root, edge_path, safe)
  let stale_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    process_kill.stale_edges(indexed, [#("albedo_http/pool", "stale edge")])
  }
  assert_problems("stale edge", stale_problems, [
    process_kill.StaleEdge("albedo_http/pool"),
  ])

  write_file(root, edge_path, "pub fn broken( {\n")
  let parse_problems = {
    use indexed <- index.scoped_for_allowlists(root)
    process_kill.stale_edges(indexed, [#("albedo_http/pool", "broken edge")])
  }
  assert_problems("parse error edge", parse_problems, [
    process_kill.ParseError(edge_path),
  ])

  let assert Ok(_) = simplifile.delete(root <> "/" <> edge_path)
  Nil
}

fn assert_problems(
  label: String,
  actual: List(process_kill.EdgeProblem),
  expected: List(process_kill.EdgeProblem),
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
      panic as "unexpected process_kill stale_edges result"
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
  let errors = rule.run_on_module(process_kill.rule(indexed), module, source)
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
