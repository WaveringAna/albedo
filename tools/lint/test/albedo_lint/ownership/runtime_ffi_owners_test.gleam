//// Parser-based tests for the runtime FFI owner rules:
//// `albedo_env_owner`, `albedo_term_codec`, and `albedo_unicode_owner`.

import albedo_lint/index
import albedo_lint/rules/ownership/env_owner
import albedo_lint/rules/ownership/unicode_owner
import albedo_lint/rules/storage/term_codec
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

/// Check all three runtime FFI owner rules against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_bytes", "albedo_bytes"),
      #("packages/albedo_env", "albedo_env"),
      #("packages/albedo_file", "albedo_file"),
      #("packages/albedo_http", "albedo_http"),
      #("packages/albedo_ports", "albedo_ports"),
      #("packages/albedo_protect", "albedo_protect"),
      #("packages/albedo_sdk", "albedo_sdk"),
      #("packages/aws_event_stream", "aws_event_stream"),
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
  env_owner_checks(root)
  term_codec_checks(root)
  unicode_owner_checks(root)
}

fn env_owner_checks(root: String) -> Nil {
  let getenv = bind("os", "getenv")
  let putenv = bind("os", "putenv")
  let unsetenv = bind("os", "unsetenv")
  let env = bind("os", "env")
  let getpid = bind("os", "getpid")

  // Violations in daemon, SDK, and extension source modules.
  check(root, env_owner.rule, daemon, getenv, 1)
  check(root, env_owner.rule, daemon, putenv, 1)
  check(root, env_owner.rule, daemon, unsetenv, 1)
  check(root, env_owner.rule, daemon, env, 1)
  check(root, env_owner.rule, sdk, getenv, 1)
  check(root, env_owner.rule, ext, getenv, 1)

  // Unrelated os bindings are allowed.
  check(root, env_owner.rule, daemon, getpid, 0)

  // Owner is exempt for all four functions.
  let all_four =
    "@external(erlang, \"os\", \"getenv\")\nfn a() -> Nil\n@external(erlang, \"os\", \"putenv\")\nfn b() -> Nil\n@external(erlang, \"os\", \"unsetenv\")\nfn c() -> Nil\n@external(erlang, \"os\", \"env\")\nfn d() -> Nil\n"
  check(
    root,
    env_owner.rule,
    "packages/albedo_env/src/albedo_env.gleam",
    all_four,
    0,
  )

  // `albedo_ports/subprocess` routes through `albedo_env`, so all four are flagged.
  let subprocess = "packages/albedo_ports/src/albedo_ports/subprocess.gleam"
  check(root, env_owner.rule, subprocess, env, 1)
  check(root, env_owner.rule, subprocess, getenv, 1)
  check(root, env_owner.rule, subprocess, putenv, 1)
  check(root, env_owner.rule, subprocess, unsetenv, 1)

  // Top-level test files are exempt, and a twin in test/ or an edge never
  // hides a non-exempt src/ finding.
  check(
    root,
    env_owner.rule,
    "apps/albedo/test/albedo/env_test.gleam",
    getenv,
    0,
  )
  check(
    root,
    env_owner.rule,
    "packages/albedo_ports/test/albedo_ports/subprocess_test.gleam",
    putenv,
    0,
  )
  check_twin(root, env_owner.rule, subprocess, daemon, env, 1)
  check_twin(
    root,
    env_owner.rule,
    "apps/albedo/test/albedo/env_twin_test.gleam",
    daemon,
    getenv,
    1,
  )
}

fn term_codec_checks(root: String) -> Nil {
  let encode = bind("erlang", "term_to_binary")
  let decode = bind("erlang", "binary_to_term")
  let other = bind("erlang", "byte_size")

  // Violations in daemon, SDK, and extension source modules.
  check(root, term_codec.rule, daemon, encode, 1)
  check(root, term_codec.rule, daemon, decode, 1)
  check(root, term_codec.rule, sdk, encode, 1)
  check(root, term_codec.rule, ext, decode, 1)

  // Unrelated erlang bindings are allowed.
  check(root, term_codec.rule, daemon, other, 0)

  // Owner is exempt.
  let both =
    "@external(erlang, \"erlang\", \"term_to_binary\")\nfn a() -> Nil\n@external(erlang, \"erlang\", \"binary_to_term\")\nfn b() -> Nil\n"
  check(
    root,
    term_codec.rule,
    "packages/albedo_bytes/src/albedo_bytes/term_codec.gleam",
    both,
    0,
  )

  // Edge `albedo/assembly/composition/extension_cache` is exempt for `binary_to_term`
  // only, not `term_to_binary`.
  let cache =
    "apps/albedo/src/albedo/assembly/composition/extension_cache.gleam"
  check(root, term_codec.rule, cache, decode, 0)
  check(root, term_codec.rule, cache, encode, 1)

  // `albedo_file/journal` routes through `albedo_bytes/term_codec`, so both are flagged.
  let journal = "packages/albedo_file/src/albedo_file/journal.gleam"
  check(root, term_codec.rule, journal, both, 2)

  // Test files are exempt, and a twin in an edge never hides a src/ finding.
  check(
    root,
    term_codec.rule,
    "apps/albedo/test/albedo/records/storage/term_test.gleam",
    both,
    0,
  )
  check_twin(root, term_codec.rule, cache, daemon, decode, 1)
  check_twin(root, term_codec.rule, journal, daemon, encode, 1)
}

fn unicode_owner_checks(root: String) -> Nil {
  let to_bin = bind("unicode", "characters_to_binary")
  let to_list = bind("unicode", "characters_to_list")

  // Violations in daemon, SDK, HTTP, and extension source modules.
  check(root, unicode_owner.rule, daemon, to_bin, 1)
  check(root, unicode_owner.rule, sdk, to_bin, 1)
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_http/src/albedo_http.gleam",
    to_bin,
    1,
  )
  check(root, unicode_owner.rule, ext, to_bin, 1)

  // Other unicode functions are not flagged by this rule.
  check(root, unicode_owner.rule, daemon, to_list, 0)

  // Owners are exempt.
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_bytes/src/albedo_bytes.gleam",
    to_bin,
    0,
  )
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_bytes/src/albedo_bytes/text.gleam",
    to_bin,
    0,
  )

  // Leaf package edges without an `albedo_bytes` dependency are exempt.
  list.each(
    [
      "packages/albedo_env/src/albedo_env.gleam",
      "packages/albedo_protect/src/albedo_protect.gleam",
      "packages/aws_event_stream/src/aws_event_stream.gleam",
    ],
    fn(edge) { check(root, unicode_owner.rule, edge, to_bin, 0) },
  )
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_file/src/albedo_file.gleam",
    to_bin,
    1,
  )
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_file/src/albedo_file/info.gleam",
    to_bin,
    1,
  )
  check(
    root,
    unicode_owner.rule,
    "packages/albedo_ports/src/albedo_ports/subprocess.gleam",
    to_bin,
    1,
  )

  // Test files are exempt, and a twin in an edge never hides a src/ finding.
  check(
    root,
    unicode_owner.rule,
    "apps/albedo/test/albedo/unicode_test.gleam",
    to_bin,
    0,
  )
  check_twin(
    root,
    unicode_owner.rule,
    "packages/albedo_env/src/albedo_env.gleam",
    daemon,
    to_bin,
    1,
  )
}

fn bind(module: String, function: String) -> String {
  "@external(erlang, \""
  <> module
  <> "\", \""
  <> function
  <> "\")\nfn f() -> Nil\n"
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
