//// Parses fixture modules to check the file ownership rule: `@external`
//// bindings to Erlang's `file`, `filename`, and `filelib` belong in
//// `albedo_file` and its submodules, except for the explicit per-operation
//// `edges` allow-list.

import albedo_lint/index
import albedo_lint/rules/ownership/file_owner
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const daemon = "apps/albedo/src/albedo/session/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Raw file, filename, and filelib externals are flagged in daemon, SDK,
  // package, and extension sources.
  let read_file =
    "@external(erlang, \"file\", \"read_file\")\nfn read_file(path: String) -> String\n"
  let join_path =
    "@external(erlang, \"filename\", \"join\")\nfn join(a: String, b: String) -> String\n"
  let is_dir =
    "@external(erlang, \"filelib\", \"is_dir\")\nfn is_dir(path: String) -> Bool\n"

  check(root, daemon, read_file, 1)
  check(root, daemon, join_path, 1)
  check(root, daemon, is_dir, 1)
  check(root, "packages/albedo_sdk/src/albedo_sdk/fixture.gleam", read_file, 1)
  check(
    root,
    "extensions/files/src/albedo_ext_files/fixture.gleam",
    join_path,
    1,
  )

  // Non-file Erlang externals and non-Erlang externals are untouched.
  check(
    root,
    daemon,
    "@external(erlang, \"os\", \"cmd\")\nfn cmd(c: String) -> String\n",
    0,
  )
  check(
    root,
    daemon,
    "@external(javascript, \"file\", \"read_file\")\nfn read_file(path: String) -> String\n",
    0,
  )

  // The owner package (`albedo_file` and `albedo_file/*`) and tests are exempt.
  check(root, "packages/albedo_file/src/albedo_file.gleam", read_file, 0)
  check(root, "packages/albedo_file/src/albedo_file/info.gleam", read_file, 0)
  check(root, "packages/albedo_file/src/albedo_file/extra.gleam", join_path, 0)
  check(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    read_file,
    0,
  )
  check(
    root,
    "packages/albedo_sdk/test/albedo_sdk/fixture_test.gleam",
    is_dir,
    0,
  )

  // Permitted per-operation edges pass, while unpermitted operations in the
  // same edge module still fail.
  check(
    root,
    "packages/albedo_ports/src/albedo_ports/subprocess.gleam",
    "@external(erlang, \"filelib\", \"is_file\")\nfn is_file(path: String) -> Bool\n",
    0,
  )
  check(
    root,
    "packages/albedo_ports/src/albedo_ports/subprocess.gleam",
    join_path,
    1,
  )
  check(
    root,
    "packages/albedo_sqlite/src/albedo_sqlite/checkpoint.gleam",
    "@external(erlang, \"file\", \"open\")\nfn open(p: String) -> String\n@external(erlang, \"file\", \"pread\")\nfn pread(f: String) -> String\n",
    0,
  )
  check(
    root,
    "packages/albedo_sqlite/src/albedo_sqlite/checkpoint.gleam",
    read_file,
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/transfer/transfer_files.gleam",
    "@external(erlang, \"file\", \"pwrite\")\nfn pwrite(f: String) -> String\n@external(erlang, \"file\", \"datasync\")\nfn datasync(f: String) -> String\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/transfer/transfer_files.gleam",
    join_path <> read_file,
    2,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/boot_code.gleam",
    "@external(erlang, \"filelib\", \"wildcard\")\nfn wildcard(p: String) -> List(String)\n",
    0,
  )
  check(root, "apps/albedo/src/albedo/lifecycle/boot_code.gleam", is_dir, 1)

  // Identical source in an exempt or edge file must never hide a violation in
  // a non-edge source module.
  let open_source =
    "@external(erlang, \"file\", \"open\")\nfn open_raw(path: String) -> String\n"
  check_pair(
    root,
    "apps/albedo/src/albedo/records/transfer/codec.gleam",
    daemon,
    open_source,
    1,
  )
  check_pair(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    read_file,
    1,
  )

  // Stale edge entries and parse errors are reported distinctly.
  let stale_root = root <> "/stale"
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/records/transfer/codec.gleam",
      "@external(erlang, \"file\", \"open\")\nfn open(p: String) -> String\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/records/transfer/broken.gleam",
      "pub fn (\n",
    )
  use stale_index <- index.scoped(stale_root)
  let problems =
    file_owner.stale_edges(stale_index, [
      #(
        "albedo/records/transfer/codec",
        [#("file", "open"), #("file", "close")],
        "test",
      ),
      #("albedo/records/transfer/broken", [#("file", "open")], "broken"),
    ])
  let assert True =
    problems
    == [
      file_owner.ParseError(
        "apps/albedo/src/albedo/records/transfer/broken.gleam",
      ),
      file_owner.StaleEdge("albedo/records/transfer/codec", "file", "close"),
    ]
  let assert True =
    string.contains(
      file_owner.describe_stale(file_owner.StaleEdge(
        "albedo/records/transfer/codec",
        "file",
        "close",
      )),
      "file_owner.gleam",
    )
  let assert True =
    !string.contains(
      file_owner.describe_stale(file_owner.ParseError(
        "apps/albedo/src/albedo/records/transfer/broken.gleam",
      )),
      "Delete it",
    )
  check_pair(
    root,
    "packages/albedo_file/src/albedo_file/copy.gleam",
    daemon,
    read_file,
    1,
  )
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(file_owner.rule(indexed), module, source)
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
  let errors = rule.run_on_module(file_owner.rule(indexed), module, source)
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
