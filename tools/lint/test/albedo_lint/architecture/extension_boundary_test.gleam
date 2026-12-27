//// Parses real imports and attributes to catch boundary visitor regressions.
//// Daemon scenarios cannot exercise lint policy or native-file indexing.

import albedo_lint/index
import albedo_lint/rules/architecture/core_extension_import
import albedo_lint/rules/architecture/extension_external
import argv
import glance
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  let directory = root <> "/extensions/alpha/src/albedo_ext_alpha/nested"
  let assert Ok(_) = simplifile.create_directory_all(directory)
  let assert Ok(_) =
    simplifile.write(directory <> "/alpha_native.erl", "-module(alpha_native).")
  let other = root <> "/extensions/beta/src/albedo_ext_beta"
  let assert Ok(_) = simplifile.create_directory_all(other)
  let assert Ok(_) =
    simplifile.write(other <> "/beta_native.erl", "-module(beta_native).")
  let sdk = root <> "/packages/albedo_sdk/src/albedo_sdk"
  let assert Ok(_) = simplifile.create_directory_all(sdk)
  let assert Ok(_) =
    simplifile.write(sdk <> "/sdk_native.erl", "-module(sdk_native).")
  list.each(["alpha", "beta", "antigravity"], fn(name) {
    let directory = root <> "/extensions/" <> name
    let assert Ok(_) = simplifile.create_directory_all(directory)
    let assert Ok(_) =
      simplifile.write(
        directory <> "/gleam.toml",
        "name = \"albedo_ext_" <> name <> "\"\n",
      )
  })
  let assert Ok(_) =
    simplifile.write(
      root <> "/packages/albedo_sdk/gleam.toml",
      "name = \"albedo_sdk\"\n",
    )
  use indexed <- index.scoped(root)
  let assert Ok("alpha") = index.native_owner(indexed, "alpha_native")
  let assert Ok("beta") = index.native_owner(indexed, "beta_native")
  let assert Error(_) = index.native_owner(indexed, "sdk_native")

  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/platform/accounts/quota.gleam",
    "import albedo_ext_codex/accounts\nimport albedo_ext_openai/extension",
    2,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/records/storage/mail.gleam",
    "import albedo_ext_mcp/extension\nimport albedo_sdk/http",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo_sdk/command.gleam",
    "import albedo_ext_skills/catalog",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/assembly/composition/extensions.gleam",
    "import albedo_ext_run/extension",
    1,
  )
  // The former checklist plan reader used an otherwise legal top-level
  // import. Only the installed list may call the extension directly.
  let registry = "src/albedo/assembly/composition/extensions.gleam"
  let declarations =
    "import albedo_ext_demo\npub fn declared() {\n  let installed: List(extension.Extension) = [albedo_ext_demo.primary(), albedo_ext_demo.secondary()]\n  installed\n}\n"
  check_at(root, core_extension_import.rule, registry, declarations, 0)
  list.each(
    [
      declarations <> "pub fn plan(session) { albedo_ext_demo.plan(session) }",
      declarations <> "pub fn callback() { albedo_ext_demo.plan }",
      declarations <> "pub fn extra() { albedo_ext_demo.primary() }",
      string.replace(declarations, "primary()", "primary(session)"),
      string.replace(
        declarations,
        "albedo_ext_demo.primary()",
        "wrap(albedo_ext_demo.primary())",
      ),
      "import albedo_ext_demo.{plan as read_plan}",
      "import albedo_ext_demo as demo",
      "@external(erlang, \"albedo_ext_demo@plan\", \"read\")\npub fn plan() -> Nil",
    ],
    fn(source) {
      check_at(root, core_extension_import.rule, registry, source, 1)
    },
  )
  check_at(
    root,
    core_extension_import.rule,
    "test/core_copy.gleam",
    "import albedo_ext_run/jobs as copied",
    0,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/session/forms.gleam",
    "import albedo_ext_beta/helper as aliased\nimport albedo_ext_beta/types.{type Thing, make}\nimport albedo_ext_beta/multi.{\n  type Other,\n  build,\n}",
    3,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/assembly/composition/extensions_index.gleam",
    "import albedo_ext_beta/helper",
    1,
  )
  let assert Ok(_) =
    simplifile.create_directory_all(
      root <> "/extensions/antigravity/src/albedo_ext_antigravity",
    )
  let assert Ok(_) =
    simplifile.write(
      root
        <> "/extensions/antigravity/src/albedo_ext_antigravity/albedo_antigravity.erl",
      "-module(albedo_antigravity).",
    )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/platform/accounts/quota.gleam",
    "@external(erlang, \"albedo_antigravity\", \"heal\")\nfn heal() -> Nil\n@external(erlang, \"sdk_native\", \"run\")\nfn run() -> Nil",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/platform/accounts/quota.gleam",
    "@external(erlang, \"alpha_native\", \"run\")\nfn run() -> Nil",
    1,
  )
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo_sdk/oauth.gleam",
    "@external(erlang, \"albedo_antigravity\", \"heal\")\nfn heal() -> Nil",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "alpha/core.gleam",
    "import albedo_ext_beta/extension",
    0,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"erlang\", \"system_time\")\npub fn now() -> Int",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"beta_native\", \"run\")\npub fn run() -> Nil",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"sdk_native\", \"run\")\npub fn run() -> Nil",
    1,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"alpha_native\", \"run\")\npub fn run() -> Nil",
    0,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(javascript, \"other\", \"run\")\npub fn run() -> Nil",
    0,
  )
  check_at(
    root,
    extension_external.rule,
    "packages/albedo_sdk/src/albedo_sdk/host.gleam",
    "@external(erlang, \"erlang\", \"system_time\")\npub fn now() -> Int",
    0,
  )
  // A workspace package under packages/ is a declared dependency: extensions
  // and core import its Gleam API, but no extension binds its Erlang module.
  check_at(
    root,
    core_extension_import.rule,
    "src/albedo/package_user.gleam",
    "import aws_sigv4.{type Credentials}\nimport aws_event_stream as eventstream",
    0,
  )
  check(
    root,
    extension_external.rule,
    "alpha/imports.gleam",
    "@external(erlang, \"aws_sigv4\", \"sign\")\npub fn sign() -> Nil",
    1,
  )
  let source =
    "import albedo/records/storage/mail as mailbox\nimport albedo/runtime/catalog.{type Catalog}\nimport albedo_ext_beta/helper\n@external(erlang, \"alpha_native\", \"run\")\npub fn run() -> Nil"
  let assert Ok(_) = simplifile.create_directory_all(root <> "/test")
  let assert Ok(_) = simplifile.write(root <> "/test/copy.gleam", source)
  let assert Ok(_) = simplifile.write(other <> "/copy.gleam", source)
  check(root, extension_external.rule, "alpha/imports.gleam", source, 1)
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  relative: String,
  source: String,
  count: Int,
) -> Nil {
  check_at(
    root,
    make_rule,
    "extensions/alpha/src/albedo_ext_" <> relative,
    source,
    count,
  )
}

/// Check a source written at a path relative to the fixture root.
fn check_at(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  assert list.length(errors) == count as source
  Nil
}
