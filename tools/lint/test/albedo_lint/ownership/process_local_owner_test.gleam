//// Parser-based tests for `albedo_process_local_owner`: Erlang process
//// dictionary bindings (`erlang:get`, `erlang:put`, `erlang:erase`) stay in
//// `albedo_process/local` and `albedo_process/flag`, except for explicit
//// lower-tier package `edges` verified by `--check-allowlists`.

import albedo_lint/index
import albedo_lint/rules/ownership/process_local_owner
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

const local_owner = "packages/albedo_process/src/albedo_process/local.gleam"

const flag_owner = "packages/albedo_process/src/albedo_process/flag.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  let bind = fn(function) {
    "@external(erlang, \"erlang\", \""
    <> function
    <> "\")\nfn raw(key: a) -> b\n"
  }
  let get_src = bind("get")
  let put_src = bind("put")
  let erase_src = bind("erase")
  let other_src =
    "@external(erlang, \"erlang\", \"process_info\")\nfn info(pid: a, item: b) -> c\n"

  // Violations for all three process-dictionary externals across daemon, SDK,
  // extension, and non-owner albedo_process modules.
  check(root, daemon, get_src, 1)
  check(root, daemon, put_src, 1)
  check(root, daemon, erase_src, 1)
  check(root, sdk, get_src, 1)
  check(root, sdk, put_src, 1)
  check(root, ext, erase_src, 1)
  check(
    root,
    "packages/albedo_process/src/albedo_process/parallel.gleam",
    put_src,
    1,
  )

  // Unrelated erlang:* externals pass cleanly.
  check(root, daemon, other_src, 0)

  // Both owners are exempt for all three externals.
  list.each([get_src, put_src, erase_src], fn(src) {
    check(root, local_owner, src, 0)
    check(root, flag_owner, src, 0)
  })

  // Test files are exempt.
  check(root, "apps/albedo/test/albedo/session/fixture_test.gleam", get_src, 0)
  check(
    root,
    "packages/albedo_process/test/albedo_process/fixture_test.gleam",
    put_src,
    0,
  )
  check(
    root,
    "extensions/demo/test/albedo_ext_demo/fixture_test.gleam",
    erase_src,
    0,
  )

  // Permitted lower-tier package edges pass for their listed functions, while
  // unlisted functions in an edge module still fail.
  check(root, "packages/albedo_http/src/albedo_http.gleam", get_src, 0)
  check(root, "packages/albedo_http/src/albedo_http.gleam", put_src, 0)
  check(root, "packages/albedo_http/src/albedo_http.gleam", erase_src, 0)
  check(root, "packages/albedo_property/src/albedo_property.gleam", get_src, 0)
  check(root, "packages/albedo_property/src/albedo_property.gleam", put_src, 0)
  check(
    root,
    "packages/albedo_property/src/albedo_property.gleam",
    erase_src,
    1,
  )

  // Twin-file safety: an identical source in an owner, edge, or test file
  // must never hide a finding in a non-exempt source module.
  check_pair(root, local_owner, daemon, get_src, 1)
  check_pair(root, flag_owner, daemon, put_src, 1)
  check_pair(
    root,
    "packages/albedo_http/src/albedo_http.gleam",
    daemon,
    erase_src,
    1,
  )
  check_pair(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    get_src,
    1,
  )

  // Stale edge entries, unreadable files, and parse errors are reported
  // distinctly.
  let stale_root = root <> "/stale"
  let _ =
    write_fixture(
      stale_root,
      "packages/albedo_property/src/albedo_property.gleam",
      get_src,
    )
  let _ =
    write_fixture(
      stale_root,
      "packages/albedo_http/src/albedo_http.gleam",
      "pub fn (\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/session/ok.gleam",
      "pub fn ok() -> Nil { Nil }\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/session/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)
  use stale_index <- index.scoped(stale_root)
  let problems =
    process_local_owner.stale_edges(stale_index, [
      #("albedo_property", ["get", "put"], "test"),
      #("albedo_http", ["get"], "broken"),
      #("albedo/session/unreadable", ["get"], "unreadable"),
      #("albedo/session/missing", ["erase"], "missing"),
    ])
  let assert True =
    problems
    == [
      process_local_owner.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      ),
      process_local_owner.ParseError(
        "packages/albedo_http/src/albedo_http.gleam",
      ),
      process_local_owner.StaleEdge("albedo_property", "put"),
      process_local_owner.StaleEdge("albedo/session/missing", "erase"),
    ]
  let assert True =
    string.contains(
      process_local_owner.describe_stale(process_local_owner.StaleEdge(
        "albedo_property",
        "put",
      )),
      "process_local_owner.gleam",
    )
  let assert True =
    !string.contains(
      process_local_owner.describe_stale(process_local_owner.ParseError(
        "packages/albedo_http/src/albedo_http.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      process_local_owner.describe_stale(process_local_owner.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      )),
      "Delete it",
    )
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(process_local_owner.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  let checked_file = write_fixture(root, checked_path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(process_local_owner.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(exempt_file)
  let assert Ok(_) = simplifile.delete(checked_file)
  assert_count(checked_path, errors, count)
}

fn write_fixture(root: String, path: String, source: String) -> String {
  case string.split(path, "/") {
    [workspace, package, ..]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> package <> "\"\n",
        )
      Nil
    }
    _ -> Nil
  }
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  file
}

fn assert_count(path: String, errors: List(rule.RuleError), count: Int) -> Nil {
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
