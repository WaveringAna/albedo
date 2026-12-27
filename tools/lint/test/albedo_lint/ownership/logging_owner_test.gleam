//// Parser-based tests for `albedo_logging_owner`: daemon and extension
//// diagnostic logging goes through `albedo_env/log` or `albedo_sdk/log`,
//// except for explicit per-function `edges` verified by `--check-allowlists`.

import albedo_lint/index
import albedo_lint/rules/ownership/logging_owner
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

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  let println_src =
    "import gleam/io\npub fn f() -> Nil { io.println(\"hi\") }\n"
  let println_err_src =
    "import gleam/io\npub fn f() -> Nil { io.println_error(\"err\") }\n"
  let print_src = "import gleam/io\npub fn f() -> Nil { io.print(\"hi\") }\n"
  let print_err_src =
    "import gleam/io\npub fn f() -> Nil { io.print_error(\"err\") }\n"
  let aliased_src =
    "import gleam/io as stdio\npub fn f() -> Nil { stdio.println_error(\"err\") }\n"
  let ref_src = "import gleam/io\npub fn f() { io.println_error }\n"
  let unqual_src =
    "import gleam/io.{println_error}\npub fn f() -> Nil { println_error(\"err\") }\n"
  let logger_src =
    "import albedo_env/log\npub fn f() -> Nil { log.warning(\"ok\") }\n"
  let sdk_logger_src =
    "import albedo_sdk/log\npub fn f() -> Nil { log.error(\"ok\") }\n"

  // Violations in daemon, SDK, and extension source modules.
  check(root, daemon, println_src, 1)
  check(root, daemon, println_err_src, 1)
  check(root, daemon, print_src, 1)
  check(root, daemon, print_err_src, 1)
  check(root, daemon, aliased_src, 1)
  check(root, daemon, ref_src, 1)
  check(root, daemon, unqual_src, 1)
  check(root, sdk, println_err_src, 1)
  check(root, ext, println_err_src, 1)

  // Logger usage passes cleanly.
  check(root, daemon, logger_src, 0)
  check(root, ext, sdk_logger_src, 0)

  // Raw OTP logger logging externals are forbidden outside albedo_env/log,
  // while handler configuration calls stay allowed.
  let logger_bind = fn(function) {
    "@external(erlang, \"logger\", \""
    <> function
    <> "\")\nfn log_raw(msg: String) -> Nil\n"
  }
  list.each(
    [
      "debug", "info", "notice", "warning", "error", "critical", "alert",
      "emergency", "log", "macro_log",
    ],
    fn(function) { check(root, daemon, logger_bind(function), 1) },
  )
  check(root, sdk, logger_bind("warning"), 1)
  check(root, ext, logger_bind("error"), 1)
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/server.gleam",
    logger_bind("error"),
    1,
  )
  check(
    root,
    "packages/albedo_env/src/albedo_env/log.gleam",
    logger_bind("error"),
    0,
  )
  check(
    root,
    "packages/albedo_env/src/albedo_env/log.gleam",
    logger_bind("warning"),
    0,
  )
  check(
    root,
    "packages/albedo_env/src/albedo_env/log.gleam",
    logger_bind("log"),
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/lifecycle.gleam",
    "@external(erlang, \"logger\", \"get_handler_config\")\nfn handler_config() -> List(a)\n",
    0,
  )
  check(
    root,
    daemon,
    "@external(erlang, \"logger\", \"set_handler_config\")\nfn set_handler(id: a, cfg: b) -> c\n",
    0,
  )
  check(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    logger_bind("error"),
    0,
  )
  check_pair(
    root,
    "packages/albedo_env/src/albedo_env/log.gleam",
    daemon,
    logger_bind("error"),
    1,
  )
  check_pair(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    logger_bind("warning"),
    1,
  )

  // Test files are exempt.
  check(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    println_err_src,
    0,
  )
  check(
    root,
    "packages/albedo_sdk/test/albedo_sdk/fixture_test.gleam",
    println_src,
    0,
  )
  check(
    root,
    "extensions/demo/test/albedo_ext_demo/fixture_test.gleam",
    println_err_src,
    0,
  )

  // Permitted per-function edges pass, while unpermitted functions in the
  // same edge module still fail.
  check(root, "apps/albedo/src/albedo/lifecycle/server.gleam", println_src, 0)
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/server.gleam",
    println_err_src,
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/lifecycle.gleam",
    println_err_src,
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/lifecycle.gleam",
    println_src,
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/storage/accounting/storage_cli.gleam",
    "import gleam/io\npub fn f() -> Nil { io.println(\"ok\")\nio.println_error(\"err\") }\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/storage/accounting/storage_cli.gleam",
    print_src,
    1,
  )
  check(root, "apps/albedo/src/albedo/session/registry.gleam", println_src, 0)
  check(
    root,
    "apps/albedo/src/albedo/session/registry.gleam",
    println_err_src,
    1,
  )
  check(
    root,
    "packages/albedo_sqlite/src/albedo_sqlite/checkpoint.gleam",
    println_err_src,
    1,
  )
  check(
    root,
    "packages/albedo_sqlite/src/albedo_sqlite/checkpoint.gleam",
    println_src,
    1,
  )
  check(
    root,
    "packages/albedo_sdk/src/albedo_sdk/startup.gleam",
    println_src,
    0,
  )
  check(
    root,
    "packages/albedo_sdk/src/albedo_sdk/startup.gleam",
    println_err_src,
    1,
  )

  // Twin-file behavior: an identical source in an edge or test file must
  // never hide a finding in a non-edge source module.
  check_pair(
    root,
    "apps/albedo/src/albedo/lifecycle/server.gleam",
    daemon,
    println_src,
    1,
  )
  check_pair(
    root,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    daemon,
    println_err_src,
    1,
  )

  // Local record shadowing: a typed local record `io` whose field is `println`
  // is resolved as a record field (not flagged), while a non-field `println_error`
  // still falls back to `gleam/io` and IS flagged.
  let record_shadow_ok =
    "import gleam/io
pub type Writer { Writer(println: fn(String) -> Nil) }
pub fn f(io: Writer) -> Nil { io.println(\"hi\") }
pub fn g() -> Nil {
  let io = Writer(println: fn(_) { Nil })
  io.println(\"hi\")
}
"
  let record_shadow_mixed =
    "import gleam/io
pub type Writer { Writer(println: fn(String) -> Nil) }
pub fn f(io: Writer) -> Nil {
  io.println(\"hi\")
  io.println_error(\"err\")
}
"
  check(root, daemon, record_shadow_ok, 0)
  check(root, daemon, record_shadow_mixed, 1)

  // Stale edge entries, unreadable files, parse errors, and local record
  // shadowing (which must not keep a stale edge alive) are reported distinctly.
  let stale_root = root <> "/stale"
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/lifecycle/server.gleam",
      println_src,
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/lifecycle/shadow_only.gleam",
      record_shadow_ok,
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/lifecycle/broken.gleam",
      "pub fn (\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/lifecycle/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)
  use stale_index <- index.scoped(stale_root)
  let problems =
    logging_owner.stale_edges(stale_index, [
      #("albedo/lifecycle/server", ["println", "println_error"], "test"),
      #("albedo/lifecycle/shadow_only", ["println"], "shadowed"),
      #("albedo/lifecycle/broken", ["println"], "broken"),
      #("albedo/lifecycle/unreadable", ["println"], "unreadable"),
      #("albedo/lifecycle/missing", ["println"], "missing"),
    ])
  let assert True =
    problems
    == [
      logging_owner.UnreadableFile(
        "apps/albedo/src/albedo/lifecycle/unreadable.gleam",
        simplifile.Eisdir,
      ),
      logging_owner.ParseError("apps/albedo/src/albedo/lifecycle/broken.gleam"),
      logging_owner.StaleEdge("albedo/lifecycle/server", "println_error"),
      logging_owner.StaleEdge("albedo/lifecycle/shadow_only", "println"),
      logging_owner.StaleEdge("albedo/lifecycle/missing", "println"),
    ]
  let assert True =
    string.contains(
      logging_owner.describe_stale(logging_owner.StaleEdge(
        "albedo/lifecycle/server",
        "println_error",
      )),
      "logging_owner.gleam",
    )
  let assert True =
    !string.contains(
      logging_owner.describe_stale(logging_owner.ParseError(
        "apps/albedo/src/albedo/lifecycle/broken.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      logging_owner.describe_stale(logging_owner.UnreadableFile(
        "apps/albedo/src/albedo/lifecycle/unreadable.gleam",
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
  let errors = rule.run_on_module(logging_owner.rule(indexed), module, source)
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
  let errors = rule.run_on_module(logging_owner.rule(indexed), module, source)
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
