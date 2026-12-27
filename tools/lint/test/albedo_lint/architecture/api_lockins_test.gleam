//// Parser-based tests for the API lock-in rules:
//// `albedo_sqlite_close`, `albedo_resolve_within`, and `albedo_http_options`.

import albedo_lint/index
import albedo_lint/rules/quality/http_options
import albedo_lint/rules/safety/resolve_within
import albedo_lint/rules/storage/sqlite_close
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

/// Check all three API lock-in rules against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_file", "albedo_file"),
      #("packages/albedo_http", "albedo_http"),
      #("packages/albedo_openai", "albedo_openai"),
      #("packages/albedo_sdk", "albedo_sdk"),
      #("packages/albedo_sqlite", "albedo_sqlite"),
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
  sqlite_close_checks(root)
  resolve_within_checks(root)
  http_options_checks(root)
}

fn sqlite_close_checks(root: String) -> Nil {
  let direct =
    "import sqlight\npub fn stop(conn: sqlight.Connection) -> Result(Nil, sqlight.Error) {\n  sqlight.close(conn)\n}\n"
  let piped =
    "import sqlight\npub fn stop(conn: sqlight.Connection) -> Result(Nil, sqlight.Error) {\n  conn |> sqlight.close\n}\n"
  let value_ref = "import sqlight\npub const closer = sqlight.close\n"
  let aliased =
    "import sqlight as db\npub fn stop(conn: db.Connection) -> Result(Nil, db.Error) {\n  db.close(conn)\n}\n"
  let unqualified =
    "import sqlight.{close}\npub fn stop(conn) {\n  close(conn)\n}\n"
  let unqualified_alias =
    "import sqlight.{close as shutdown}\npub fn stop(conn) {\n  shutdown(conn)\n}\n"
  let safe =
    "import albedo_sqlite\nimport sqlight.{type Connection}\npub fn stop(conn: Connection) -> Result(Nil, sqlight.Error) {\n  albedo_sqlite.close(conn)\n}\n"
  let other_module =
    "import other as sqlight\npub fn stop(conn) {\n  sqlight.close(conn)\n}\n"

  // Violations in daemon, SDK, extension, and albedo_sqlite submodules.
  check(root, sqlite_close.rule, daemon, direct, 1)
  check(root, sqlite_close.rule, sdk, direct, 1)
  check(root, sqlite_close.rule, ext, direct, 1)
  check(
    root,
    sqlite_close.rule,
    "packages/albedo_sqlite/src/albedo_sqlite/readers.gleam",
    direct,
    1,
  )
  check(root, sqlite_close.rule, daemon, piped, 1)
  check(root, sqlite_close.rule, daemon, value_ref, 1)
  check(root, sqlite_close.rule, daemon, aliased, 1)
  check(root, sqlite_close.rule, daemon, unqualified, 1)
  check(root, sqlite_close.rule, daemon, unqualified_alias, 1)

  // Safe wrapper and unrelated modules pass.
  check(root, sqlite_close.rule, daemon, safe, 0)
  check(root, sqlite_close.rule, daemon, other_module, 0)

  // Owner is exempt.
  let owner = "packages/albedo_sqlite/src/albedo_sqlite.gleam"
  check(root, sqlite_close.rule, owner, direct, 0)

  // Test files are exempt, and a twin in the owner or test/ never hides a
  // non-exempt src/ finding.
  check(
    root,
    sqlite_close.rule,
    "apps/albedo/test/albedo/records/storage/close_test.gleam",
    direct,
    0,
  )
  check_twin(root, sqlite_close.rule, owner, daemon, direct, 1)
  check_twin(
    root,
    sqlite_close.rule,
    "apps/albedo/test/albedo/records/storage/close_twin_test.gleam",
    daemon,
    direct,
    1,
  )
}

fn resolve_within_checks(root: String) -> Nil {
  let direct =
    "import albedo_file\npub fn open(root: String, path: String) {\n  albedo_file.resolve_within(root, path)\n}\n"
  let piped =
    "import albedo_file\npub fn open(root: String, path: String) {\n  root |> albedo_file.resolve_within(path)\n}\n"
  let value_ref =
    "import albedo_file\npub fn resolver() {\n  albedo_file.resolve_within\n}\n"
  let aliased =
    "import albedo_file as fs\npub fn open(root: String, path: String) {\n  fs.resolve_within(root, path)\n}\n"
  let unqualified =
    "import albedo_file.{resolve_within}\npub fn open(root: String, path: String) {\n  resolve_within(root, path)\n}\n"
  let unqualified_alias =
    "import albedo_file.{resolve_within as rw}\npub fn open(root: String, path: String) {\n  rw(root, path)\n}\n"
  let safe =
    "import albedo_file\npub fn open(root: String, path: String) {\n  albedo_file.read_within(root, path)\n}\n"

  // Violations in daemon, SDK, extension, and albedo_file submodules.
  check(root, resolve_within.rule, daemon, direct, 1)
  check(root, resolve_within.rule, sdk, direct, 1)
  check(root, resolve_within.rule, ext, direct, 1)
  check(
    root,
    resolve_within.rule,
    "packages/albedo_file/src/albedo_file/info.gleam",
    direct,
    1,
  )
  check(root, resolve_within.rule, daemon, piped, 1)
  check(root, resolve_within.rule, daemon, value_ref, 1)
  check(root, resolve_within.rule, daemon, aliased, 1)
  check(root, resolve_within.rule, daemon, unqualified, 1)
  check(root, resolve_within.rule, daemon, unqualified_alias, 1)

  // Safe `read_within` passes.
  check(root, resolve_within.rule, daemon, safe, 0)

  // Owner is exempt.
  let owner = "packages/albedo_file/src/albedo_file.gleam"
  check(root, resolve_within.rule, owner, direct, 0)

  // Test files are exempt, and twins never mask src/ findings.
  check(
    root,
    resolve_within.rule,
    "packages/albedo_file/test/albedo_file_test.gleam",
    direct,
    0,
  )
  check_twin(root, resolve_within.rule, owner, daemon, direct, 1)
  check_twin(
    root,
    resolve_within.rule,
    "packages/albedo_file/test/resolve_twin_test.gleam",
    daemon,
    direct,
    1,
  )
}

fn http_options_checks(root: String) -> Nil {
  let direct =
    "import albedo_http\npub fn opts() -> albedo_http.Options {\n  albedo_http.options()\n}\n"
  let record_update =
    "import albedo_http\npub fn opts() -> albedo_http.Options {\n  albedo_http.Options(..albedo_http.options())\n}\n"
  let value_ref =
    "import albedo_http\npub const builder = albedo_http.options\n"
  let aliased =
    "import albedo_http as http\npub fn opts() -> http.Options {\n  http.options()\n}\n"
  let unqualified =
    "import albedo_http.{options}\npub fn opts() {\n  options()\n}\n"
  let unqualified_alias =
    "import albedo_http.{options as default_options}\npub fn opts() {\n  default_options()\n}\n"
  let safe =
    "import albedo_http.{type Options}\nimport albedo_sdk/network_context\npub fn opts() -> Options {\n  network_context.connection_options()\n}\n"

  // Violations in daemon, non-owner SDK modules, extensions, and other packages.
  check(root, http_options.rule, daemon, direct, 1)
  check(root, http_options.rule, sdk, direct, 1)
  check(root, http_options.rule, ext, direct, 1)
  check(
    root,
    http_options.rule,
    "packages/albedo_openai/src/albedo_openai.gleam",
    direct,
    1,
  )
  check(root, http_options.rule, daemon, record_update, 1)
  check(root, http_options.rule, daemon, value_ref, 1)
  check(root, http_options.rule, daemon, aliased, 1)
  check(root, http_options.rule, daemon, unqualified, 1)
  check(root, http_options.rule, daemon, unqualified_alias, 1)

  // Safe `network_context.connection_options()` passes.
  check(root, http_options.rule, daemon, safe, 0)

  // Owners are exempt: `albedo_sdk/network_context`, `albedo_http`, and
  // `albedo_http/*`.
  let network_context =
    "packages/albedo_sdk/src/albedo_sdk/network_context.gleam"
  let http_top = "packages/albedo_http/src/albedo_http.gleam"
  let http_sub = "packages/albedo_http/src/albedo_http/buffered.gleam"
  check(root, http_options.rule, network_context, direct, 0)
  check(root, http_options.rule, http_top, direct, 0)
  check(root, http_options.rule, http_sub, direct, 0)

  // Test files are exempt, and twins in owners or test/ never mask src/.
  check(
    root,
    http_options.rule,
    "packages/albedo_http/test/albedo_http_test.gleam",
    direct,
    0,
  )
  check_twin(root, http_options.rule, network_context, daemon, direct, 1)
  check_twin(root, http_options.rule, http_sub, daemon, direct, 1)
  check_twin(
    root,
    http_options.rule,
    "apps/albedo/test/albedo/http_twin_test.gleam",
    daemon,
    direct,
    1,
  )
}

fn check_twin(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  twin_path: String,
  src_path: String,
  source: String,
  count: Int,
) -> Nil {
  write_file(root, twin_path, source)
  check(root, make_rule, src_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  write_file(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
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
