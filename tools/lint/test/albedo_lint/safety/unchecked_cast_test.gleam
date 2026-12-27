//// Parser-based tests for `albedo_unchecked_cast`: `@external(erlang,
//// "gleam_stdlib", "identity")` bindings in `src/` are refused outside the
//// reviewed per-`#(module, function)` allow-list, and stale allow-list entries
//// are rejected.

import albedo_lint/index
import albedo_lint/rules/safety/unchecked_cast.{Allowed}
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

/// Check the unchecked cast rule and stale allow-list detection against a
/// private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_bytes", "albedo_bytes"),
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

  let coerce =
    "@external(erlang, \"gleam_stdlib\", \"identity\")\nfn coerce(value: a) -> b\n"

  // Violations in daemon, SDK, package, and extension source modules.
  check(root, unchecked_cast.rule, daemon, coerce, 1)
  check(root, unchecked_cast.rule, sdk, coerce, 1)
  check(
    root,
    unchecked_cast.rule,
    "packages/albedo_bytes/src/albedo_bytes/extra.gleam",
    coerce,
    1,
  )
  check(root, unchecked_cast.rule, ext, coerce, 1)

  // Non-identity Erlang externals and non-Erlang externals are untouched.
  check(
    root,
    unchecked_cast.rule,
    daemon,
    "@external(erlang, \"gleam_stdlib\", \"iodata_append\")\nfn append(a: String, b: String) -> String\n",
    0,
  )
  check(
    root,
    unchecked_cast.rule,
    daemon,
    "@external(javascript, \"gleam_stdlib\", \"identity\")\nfn coerce(value: a) -> b\n",
    0,
  )

  // Top-level test files are exempt.
  check(
    root,
    unchecked_cast.rule,
    "apps/albedo/test/albedo/session/fixture_test.gleam",
    coerce,
    0,
  )
  check(
    root,
    unchecked_cast.rule,
    "packages/albedo_sdk/test/albedo_sdk/fixture_test.gleam",
    coerce,
    0,
  )
  check(
    root,
    unchecked_cast.rule,
    "extensions/demo/test/albedo_ext_demo/fixture_test.gleam",
    coerce,
    0,
  )

  // Reviewed `#(module, function, signature)` tuples pass, while a second
  // unreviewed cast in the same module OR a signature change on an allow-listed
  // function is flagged.
  let term_path = "packages/albedo_bytes/src/albedo_bytes/term.gleam"
  let allowed_upcast =
    "@external(erlang, \"gleam_stdlib\", \"identity\")\npub fn to_dynamic(value: a) -> Dynamic\n"
  let widened_upcast =
    "@external(erlang, \"gleam_stdlib\", \"identity\")\npub fn to_dynamic(value: a) -> b\n"
  check(root, unchecked_cast.rule, term_path, allowed_upcast, 0)
  check(root, unchecked_cast.rule, term_path, allowed_upcast <> coerce, 1)
  check(root, unchecked_cast.rule, term_path, widened_upcast, 1)

  let process_path = "packages/albedo_process/src/albedo_process.gleam"
  let allowed_pid =
    "@external(erlang, \"gleam_stdlib\", \"identity\")\nfn unsafe_pid(value: Dynamic) -> Pid\n"
  let widened_pid =
    "@external(erlang, \"gleam_stdlib\", \"identity\")\nfn unsafe_pid(value: Dynamic) -> a\n"
  check(root, unchecked_cast.rule, process_path, allowed_pid, 0)
  check(root, unchecked_cast.rule, process_path, allowed_pid <> coerce, 1)
  check(root, unchecked_cast.rule, process_path, widened_pid, 1)

  // Identical source in a test file or an allow-listed module must never hide
  // a violation in a non-allow-listed source module.
  check_twin(
    root,
    unchecked_cast.rule,
    "apps/albedo/test/albedo/session/twin_test.gleam",
    daemon,
    coerce,
    1,
  )
  check_twin(root, unchecked_cast.rule, term_path, daemon, allowed_upcast, 1)

  // Stale allow-list detection rejects missing modules, removed/renamed
  // functions, and functions that no longer use gleam_stdlib:identity.
  let stale_root = root <> "/stale"
  let assert Ok(_) = simplifile.create_directory_all(stale_root)
  write_file(stale_root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write_file(
    stale_root,
    "apps/albedo/src/albedo/live.gleam",
    "@external(erlang, \"gleam_stdlib\", \"identity\")\nfn kept(value: a) -> b\nfn normal(value: a) -> a {\n  value\n}\n",
  )
  write_file(stale_root, "apps/albedo/src/albedo/broken.gleam", "pub fn (\n")
  let entries = [
    Allowed("albedo/live", "kept", "a -> b", "present"),
    Allowed("albedo/live", "kept", "a -> Dynamic", "wrong signature"),
    Allowed("albedo/live", "normal", "a -> a", "no longer external"),
    Allowed("albedo/live", "removed", "a -> b", "deleted function"),
    Allowed("albedo/missing", "coerce", "a -> b", "deleted module"),
    Allowed("albedo/broken", "coerce", "a -> b", "broken syntax"),
  ]
  use stale_index <- index.scoped(stale_root)
  let stale = unchecked_cast.stale_entries(stale_index, entries)
  let stale_keys =
    list.map(stale, fn(problem) {
      case problem {
        unchecked_cast.StaleEntry(entry) ->
          entry.module <> "." <> entry.function <> ":" <> entry.signature
        unchecked_cast.ParseError(path) -> "parse:" <> path
      }
    })
  case
    stale_keys
    == [
      "parse:apps/albedo/src/albedo/broken.gleam",
      "albedo/live.kept:a -> Dynamic",
      "albedo/live.normal:a -> a",
      "albedo/live.removed:a -> b",
      "albedo/missing.coerce:a -> b",
    ]
  {
    True -> Nil
    False -> {
      io.println_error(
        "unexpected stale entries: " <> string.inspect(stale_keys),
      )
      panic as "stale_entries mismatch"
    }
  }
  let assert Ok(live_source) =
    simplifile.read(stale_root <> "/apps/albedo/src/albedo/live.gleam")
  let assert Ok(live_module) = glance.module(live_source)
  let custom_errors =
    rule.run_on_module(
      unchecked_cast.rule_with(stale_index, [
        Allowed("albedo/live", "kept", "a -> b", "present"),
      ]),
      live_module,
      live_source,
    )
  assert_count("albedo/live", custom_errors, 0)
  Nil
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
  assert_count(path, errors, count)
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

fn write_file(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
