//// Parser-based tests for OS and base64 ownership rules:
//// - `albedo_os_owner`: `os:cmd` is banned everywhere in `src/`, `os:getpid`
////   and `os:type` stay in `albedo_env`, and explicit per-function edges
////   (`albedo_clock` `system_time`, `albedo_ports` `find_executable`,
////   `albedo_http` `type`) are verified by `--check-allowlists`.
//// - `albedo_base64_owner`: Erlang `base64:*` bindings stay in `albedo_bytes`
////   with zero exceptions.

import albedo_lint/index
import albedo_lint/rules/ownership/base64_owner
import albedo_lint/rules/ownership/os_owner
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

const env_owner = "packages/albedo_env/src/albedo_env.gleam"

const clock_edge = "packages/albedo_clock/src/albedo_clock.gleam"

const ports_edge = "packages/albedo_ports/src/albedo_ports.gleam"

const http_edge = "packages/albedo_http/src/albedo_http.gleam"

const bytes_owner = "packages/albedo_bytes/src/albedo_bytes.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rules against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  test_os_owner(root)
  test_base64_owner(root)
  Nil
}

fn test_os_owner(root: String) -> Nil {
  let bind = fn(function) {
    "@external(erlang, \"os\", \"" <> function <> "\")\nfn raw() -> Nil\n"
  }
  let cmd_src = bind("cmd")
  let getpid_src = bind("getpid")
  let type_src = bind("type")
  let find_src = bind("find_executable")
  let time_src = bind("system_time")
  let version_src = bind("version")
  let getenv_src = bind("getenv")
  let env_src = bind("env")
  let other_src = "@external(erlang, \"erlang\", \"node\")\nfn node() -> Nil\n"

  // os:cmd, os:getpid, os:type, os:find_executable, os:system_time, and
  // unreviewed os:* functions are flagged across daemon, SDK, and extension.
  check(root, os_owner.rule, daemon, cmd_src, 1)
  check(root, os_owner.rule, daemon, getpid_src, 1)
  check(root, os_owner.rule, daemon, type_src, 1)
  check(root, os_owner.rule, daemon, find_src, 1)
  check(root, os_owner.rule, daemon, time_src, 1)
  check(root, os_owner.rule, daemon, version_src, 1)
  check(root, os_owner.rule, sdk, getpid_src, 1)
  check(root, os_owner.rule, ext, cmd_src, 1)

  // Env functions belong to albedo_env_owner, not albedo_os_owner.
  check(root, os_owner.rule, daemon, getenv_src, 0)
  check(root, os_owner.rule, daemon, env_src, 0)

  // Unrelated erlang modules pass.
  check(root, os_owner.rule, daemon, other_src, 0)

  // albedo_env is exempt for getpid and type, but NOT for cmd or unreviewed os:*.
  check(root, os_owner.rule, env_owner, getpid_src, 0)
  check(root, os_owner.rule, env_owner, type_src, 0)
  check(root, os_owner.rule, env_owner, cmd_src, 1)
  check(root, os_owner.rule, env_owner, version_src, 1)

  // Per-function edges allow only their listed function, never cmd or others.
  check(root, os_owner.rule, clock_edge, time_src, 0)
  check(root, os_owner.rule, clock_edge, cmd_src, 1)
  check(root, os_owner.rule, clock_edge, getpid_src, 1)

  check(root, os_owner.rule, ports_edge, find_src, 0)
  check(root, os_owner.rule, ports_edge, cmd_src, 1)
  check(root, os_owner.rule, ports_edge, type_src, 1)

  check(root, os_owner.rule, http_edge, type_src, 1)
  check(root, os_owner.rule, http_edge, cmd_src, 1)
  check(root, os_owner.rule, http_edge, getpid_src, 1)

  // Test files are exempt.
  check(
    root,
    os_owner.rule,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    cmd_src,
    0,
  )
  check(
    root,
    os_owner.rule,
    "packages/albedo_env/test/albedo_env_test.gleam",
    getpid_src,
    0,
  )

  // Twin-file safety: an identical source in the owner, an edge, or a test
  // file must never hide a finding in a non-exempt source module.
  check_pair(root, os_owner.rule, env_owner, daemon, getpid_src, 1)
  check_pair(root, os_owner.rule, ports_edge, daemon, find_src, 1)
  check_pair(
    root,
    os_owner.rule,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    cmd_src,
    1,
  )

  // Stale edge entries, unreadable files, and parse errors are reported
  // distinctly.
  let stale_root = root <> "/stale_os"
  let _ = write_fixture(stale_root, http_edge, type_src)
  let _ =
    write_fixture(
      stale_root,
      "packages/albedo_ports/src/albedo_ports/broken.gleam",
      "pub fn (\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/session/clean.gleam",
      "pub fn clean() -> Nil { Nil }\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/session/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)
  use stale_index <- index.scoped(stale_root)
  let problems =
    os_owner.stale_edges(stale_index, [
      #("albedo_http", ["type", "getpid"], "partial"),
      #("albedo_ports/broken", ["find_executable"], "broken"),
      #("albedo/session/unreadable", ["type"], "unreadable"),
      #("albedo/session/clean", ["type"], "clean"),
      #("albedo/session/missing", ["type"], "missing"),
    ])
  let assert True =
    problems
    == [
      os_owner.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      ),
      os_owner.ParseError("packages/albedo_ports/src/albedo_ports/broken.gleam"),
      os_owner.StaleEdge("albedo_http", "getpid"),
      os_owner.StaleEdge("albedo/session/clean", "type"),
      os_owner.StaleEdge("albedo/session/missing", "type"),
    ]
  let assert True =
    string.contains(
      os_owner.describe_stale(os_owner.StaleEdge("albedo_http", "getpid")),
      "os_owner.gleam",
    )
  let assert True =
    !string.contains(
      os_owner.describe_stale(os_owner.ParseError(
        "packages/albedo_ports/src/albedo_ports/broken.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      os_owner.describe_stale(os_owner.UnreadableFile(
        "apps/albedo/src/albedo/session/unreadable.gleam",
        simplifile.Eisdir,
      )),
      "Delete it",
    )

  // An unreadable workspace package directory is reported as UnreadableFile,
  // never as a StaleEdge telling the contributor to delete a valid entry.
  let locked_root = root <> "/locked_pkg_os"
  let _ = write_fixture(locked_root, http_edge, type_src)
  let locked_pkg = locked_root <> "/packages/albedo_http"
  let assert Ok(_) = simplifile.set_permissions_octal(locked_pkg, 0o000)
  let restricted = case simplifile.is_file(locked_pkg <> "/gleam.toml") {
    Error(simplifile.Eacces) -> True
    _ -> False
  }
  let locked_problems = case restricted {
    True -> {
      use locked_index <- index.scoped_for_allowlists(locked_root)
      os_owner.stale_edges(locked_index, [
        #("albedo_http", ["type"], "http"),
      ])
    }
    False -> []
  }
  let assert Ok(_) = simplifile.set_permissions_octal(locked_pkg, 0o755)
  case restricted {
    True -> {
      let assert [os_owner.UnreadableFile(_, simplifile.Eacces)] =
        locked_problems
      Nil
    }
    False -> Nil
  }
  Nil
}

fn test_base64_owner(root: String) -> Nil {
  let bind = fn(function) {
    "@external(erlang, \"base64\", \""
    <> function
    <> "\")\nfn raw(data: String) -> BitArray\n"
  }
  let decode_src = bind("decode")
  let encode_src = bind("encode")
  let other_src =
    "@external(erlang, \"binary\", \"copy\")\nfn copy(bytes: BitArray) -> BitArray\n"

  // Any base64:* external is flagged across daemon, SDK, extension,
  // albedo_image, and other albedo_bytes submodules.
  check(root, base64_owner.rule, daemon, decode_src, 1)
  check(root, base64_owner.rule, sdk, encode_src, 1)
  check(root, base64_owner.rule, ext, decode_src, 1)
  check(
    root,
    base64_owner.rule,
    "packages/albedo_image/src/albedo_image.gleam",
    decode_src,
    1,
  )
  check(
    root,
    base64_owner.rule,
    "packages/albedo_bytes/src/albedo_bytes/digest.gleam",
    decode_src,
    1,
  )

  // Unrelated externals pass.
  check(root, base64_owner.rule, daemon, other_src, 0)

  // Owner module is exempt.
  check(root, base64_owner.rule, bytes_owner, decode_src, 0)
  check(root, base64_owner.rule, bytes_owner, encode_src, 0)

  // Test files are exempt.
  check(
    root,
    base64_owner.rule,
    "apps/albedo/test/albedo/records/storage/images_test.gleam",
    decode_src,
    0,
  )
  check(
    root,
    base64_owner.rule,
    "packages/albedo_bytes/test/albedo_bytes_test.gleam",
    encode_src,
    0,
  )

  // Twin-file safety: an identical source in the owner or a test file must
  // never hide a finding in a non-exempt source module.
  check_pair(root, base64_owner.rule, bytes_owner, daemon, decode_src, 1)
  check_pair(
    root,
    base64_owner.rule,
    "apps/albedo/test/albedo/records/storage/images_test.gleam",
    daemon,
    decode_src,
    1,
  )
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  let checked_file = write_fixture(root, checked_path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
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
