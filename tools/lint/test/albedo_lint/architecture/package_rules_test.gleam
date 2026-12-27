//// The lint follows code into workspace packages. Fixtures use the SDK and
//// extension package module names. Forbidden operations must be refused there,
//// and `albedo_package_external` must bind a package to its own Erlang and
//// OTP. A rule keyed to a fixed source path would pass these silently.

import albedo_lint/capability_table
import albedo_lint/index
import albedo_lint/layout
import albedo_lint/rules/architecture/core_extension_import
import albedo_lint/rules/architecture/core_layers
import albedo_lint/rules/architecture/extension_external
import albedo_lint/rules/architecture/extension_isolation
import albedo_lint/rules/architecture/package_external
import albedo_lint/rules/architecture/package_layers
import albedo_lint/rules/architecture/unused_exports
import albedo_lint/rules/ownership/atomics_owner
import albedo_lint/rules/ownership/base64_owner
import albedo_lint/rules/ownership/clock
import albedo_lint/rules/ownership/env_owner
import albedo_lint/rules/ownership/logging_owner
import albedo_lint/rules/ownership/os_owner
import albedo_lint/rules/ownership/process_local_owner
import albedo_lint/rules/ownership/process_registration
import albedo_lint/rules/ownership/unicode_owner
import albedo_lint/rules/ownership/unique_integer_owner
import albedo_lint/rules/quality/http_options
import albedo_lint/rules/quality/nolint_reason
import albedo_lint/rules/quality/refusal_owner
import albedo_lint/rules/quality/text_decisions
import albedo_lint/rules/quality/text_scalars
import albedo_lint/rules/quality/token_estimates
import albedo_lint/rules/safety/banned_stdlib
import albedo_lint/rules/safety/dynamic_atom
import albedo_lint/rules/safety/extension_capability
import albedo_lint/rules/safety/resolve_within
import albedo_lint/rules/storage/extension_raw_store
import albedo_lint/rules/storage/sqlite_close
import albedo_lint/rules/storage/table_ownership
import albedo_lint/rules/storage/term_codec
import argv
import glance
import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/order
import gleam/string
import glinter
import glinter/rule
import simplifile

/// An extension package whose modules took the package's name.
const renamed = "extensions/demo/src/albedo_ext_demo/"

/// The SDK's modules in its package, renamed to `albedo_sdk/<name>`.
const sdk = "packages/albedo_sdk/src/albedo_sdk/"

/// A general workspace package.
const helper = "packages/albedo_demo/"

const helper_config =
  "name = \"albedo_demo\"
version = \"0.1.0\"
target = \"erlang\"

[dependencies]
gleam_stdlib = \">= 1.0.0 and < 2.0.0\"
# A comment is not a dependency = \"x\"
albedo_other = { path = \"../albedo_other\" }

[dev_dependencies]
gleeunit = \">= 1.0.0 and < 2.0.0\"
"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  layout_names_modules()
  write(root, helper <> "gleam.toml", helper_config)
  write(root, helper <> "src/albedo_demo_ffi.erl", "-module(albedo_demo_ffi).")
  write(
    root,
    helper <> "test/albedo_demo_fixture.erl",
    "-module(albedo_demo_fixture).",
  )
  write(root, "packages/albedo_other/gleam.toml", "name = \"albedo_other\"\n")
  write(
    root,
    "packages/albedo_other/src/albedo_other_ffi.erl",
    "-module(albedo_other_ffi).",
  )
  write(root, "extensions/demo/gleam.toml", "name = \"albedo_ext_demo\"\n")
  write(
    root,
    "extensions/demo/src/albedo_ext_demo_ffi.erl",
    "-module(albedo_ext_demo_ffi).",
  )
  write(
    root,
    "packages/albedo_sdk/gleam.toml",
    "name = \"albedo_sdk\"\n\n[dependencies]\nyamerl = \">= 0.10.0 and < 1.0.0\"\n",
  )
  index_reads_packages(root)
  package_bindings(root)
  moved_extensions(root)
  moved_extension_rules(root)
  moved_sdk(root)
  text_and_tokens(root)
  clock_and_duplicate_paths(root)
  clock_shadowing(root)
  clock_unvisited_positions(root)
  glinter_test_ignores_and_twins(root)
  capability_table_moves()
  real_extension_packages()
}

fn layout_names_modules() -> Nil {
  let assert Ok("a/b") = layout.module_of("src/a/b.gleam")
  let assert Ok("a/b") = layout.module_of("packages/p/src/a/b.gleam")
  let assert Ok("p_ffi") = layout.module_of("packages/p/src/p_ffi.erl")
  let assert Error(Nil) = layout.module_of("packages/p/test/a_test.gleam")
  let assert Error(Nil) = layout.module_of("test/a_test.gleam")
  let assert Error(Nil) = layout.module_of("elsewhere/p/src/a.gleam")
  let assert Ok("demo") = layout.extension_of(renamed <> "feature.gleam")
  let assert Ok("demo") =
    layout.extension_of("extensions/demo/src/albedo_ext_demo.gleam")
  let assert Ok("demo") =
    layout.extension_of("extensions/demo/src/albedo_ext_demo_ffi.erl")
  let assert Error(Nil) =
    layout.extension_of("extensions/demo/test/feature_test.gleam")
  let assert Ok("opencode_go") =
    layout.extension_of_module("albedo_ext_opencode_go/wire")
  let assert Error(Nil) = layout.extension_of(sdk <> "store.gleam")
  let assert True = layout.is_sdk(sdk <> "settings/declared.gleam")
  let assert False = layout.is_sdk("src/albedo_sdkx/store.gleam")
  let assert False = layout.is_sdk("src/albedo/workspace/worktree.gleam")
  let assert True =
    layout.is_registry(
      "packages/albedo/src/albedo/assembly/composition/extensions.gleam",
    )
  Nil
}

fn index_reads_packages(root: String) -> Nil {
  use indexed <- index.scoped(root)
  // An extension package owns its Erlang, under either module naming.
  let assert Ok("demo") = index.native_owner(indexed, "albedo_ext_demo_ffi")
  let assert Error(Nil) = index.native_owner(indexed, "albedo_demo_ffi")
  let assert Ok(package) = index.package(indexed, "packages/albedo_demo")
  let assert ["albedo_demo_ffi"] = package.natives
  let assert ["albedo_demo_fixture"] = package.test_natives
  let assert ["albedo_other", "gleam_stdlib"] = package.dependencies
  let assert ["gleeunit"] = package.dev_dependencies
  let assert True = index.is_otp(indexed, "ets")
  let assert False = index.is_otp(indexed, "albedo_demo_ffi")
  Nil
}

fn package_bindings(root: String) -> Nil {
  let source = helper <> "src/albedo_demo/binding.gleam"
  let test_ = helper <> "test/albedo_demo/binding_test.gleam"
  let bind = fn(module) {
    "@external(erlang, \"" <> module <> "\", \"f\")\npub fn f() -> Nil\n"
  }
  // Its own Erlang and OTP, such as the ets:new albedo_process/registry
  // makes for its callers (a reviewed `Facility` registration).
  check(root, package_external.rule, source, bind("albedo_demo_ffi"), 0)
  check(root, package_external.rule, source, bind("ets"), 0)
  check(root, package_external.rule, source, bind("erlang"), 0)
  // A compiled Gleam name, another package's Erlang, and an unknown module.
  check(root, package_external.rule, source, bind("albedo_process@registry"), 1)
  check(root, package_external.rule, source, bind("albedo_other_ffi"), 1)
  check(root, package_external.rule, source, bind("not_a_module"), 1)
  // A test's Erlang is the package's tests' to bind, not its source's.
  check(root, package_external.rule, source, bind("albedo_demo_fixture"), 1)
  check(root, package_external.rule, test_, bind("albedo_demo_fixture"), 0)
  // A Hex dependency's Erlang, only when the package names that dependency.
  check(root, package_external.rule, source, bind("gleam_stdlib"), 0)
  check(root, package_external.rule, source, bind("esqlite3"), 1)
  check(root, package_external.rule, source, bind("yamerl_constr"), 1)
  // albedo's own src/ is not a workspace package.
  check(
    root,
    package_external.rule,
    "src/albedo/session/binding.gleam",
    bind("albedo_other_ffi"),
    0,
  )
  // An extension package gets the strict extension rule on top: OTP passes
  // the package rule and is still refused for an extension.
  check(root, package_external.rule, renamed <> "native.gleam", bind("os"), 0)
  check(root, extension_external.rule, renamed <> "native.gleam", bind("os"), 1)
  check(
    root,
    extension_external.rule,
    renamed <> "native.gleam",
    bind("albedo_ext_demo_ffi"),
    0,
  )
}

fn moved_extensions(root: String) -> Nil {
  list.each([renamed], fn(directory) {
    check(
      root,
      extension_raw_store.rule,
      directory <> "store_use.gleam",
      "import albedo_sdk/store",
      1,
    )
  })
  // Only the registry may import an extension top module.
  check_errors(
    root,
    core_extension_import.rule,
    "src/albedo/session/reach.gleam",
    "import albedo_ext_demo\nimport albedo_ext_demo/feature",
    [
      #(
        "albedo_ext_demo is an extension module imported from core",
        "import albedo_ext_demo",
      ),
      #(
        "albedo_ext_demo/feature is an extension module imported from core",
        "import albedo_ext_demo/feature",
      ),
    ],
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/assembly/composition/extensions.gleam",
    "import albedo_ext_demo",
    0,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/assembly/composition/extensions.gleam",
    "import albedo_ext_demo/feature",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/assembly/composition/extensions.gleam",
    "@external(erlang, \"albedo_ext_demo_ffi\", \"f\")\npub fn f() -> Nil\n",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/another_core_module.gleam",
    "import albedo_ext_demo",
    1,
  )
  check(
    root,
    core_extension_import.rule,
    "src/albedo/session/reach.gleam",
    "@external(erlang, \"albedo_ext_demo_ffi\", \"f\")\npub fn f() -> Nil\n",
    1,
  )
}

/// Every rule that holds an extension's code keeps holding it in its package,
/// under either module naming: native bindings, process
/// registration, clocks, text, token estimates, and tables. The capability
/// rule's package fixtures are in `capability_rules_test`, which loads the
/// real SDK they need.
fn moved_extension_rules(root: String) -> Nil {
  // A core table and a table another extension creates.
  write(root, "extensions/beta/gleam.toml", "name = \"albedo_ext_beta\"\n")
  write(
    root,
    "src/albedo/session/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS sessions(id)\"",
  )
  write(
    root,
    "extensions/beta/src/albedo_ext_beta/schema.gleam",
    "pub const schema = \"CREATE TABLE IF NOT EXISTS beta_things(id)\"\npub const tables = [\"beta_things\"]",
  )
  list.each([renamed], fn(directory) {
    // The package declares its tables where the index reads them.
    write(
      root,
      directory <> "schema.gleam",
      "pub const schema = \"CREATE TABLE IF NOT EXISTS demo_items(id)\"\npub const tables = [\"demo_items\"]",
    )
    let read = fn(table) {
      "pub fn read(db) { storage.rows(db, \"SELECT * FROM "
      <> table
      <> "\", [], d) }"
    }
    check(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("demo_items"),
      0,
    )
    check(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("sessions"),
      1,
    )
    check_errors(
      root,
      table_ownership.rule,
      directory <> "ledger.gleam",
      read("beta_things"),
      [
        #(
          "beta_things belongs to the beta extension",
          "\"SELECT * FROM beta_things\"",
        ),
        #(
          "beta_things is not a table the demo extension declares",
          "\"SELECT * FROM beta_things\"",
        ),
      ],
    )
    let assert Ok(_) =
      simplifile.delete(root <> "/" <> directory <> "schema.gleam")
    check(
      root,
      extension_external.rule,
      directory <> "native.gleam",
      "@external(erlang, \"os\", \"getenv\")\npub fn getenv(name: String) -> a\n",
      1,
    )
    check(
      root,
      process_registration.rule,
      directory <> "names.gleam",
      "@external(erlang, \"persistent_term\", \"put\")\npub fn put(key: a, value: b) -> Nil\n",
      1,
    )
    check(
      root,
      clock.rule,
      directory <> "timing.gleam",
      "@external(erlang, \"os\", \"system_time\")\npub fn now() -> Int\n",
      1,
    )
    check(
      root,
      text_scalars.rule,
      directory <> "cut.gleam",
      "import gleam/string\npub fn cut(text: String) { string.slice(text, 0, 10) }",
      1,
    )
    check(
      root,
      text_decisions.rule,
      directory <> "words.gleam",
      "import gleam/string\npub fn a(error: String) { string.contains(error, \"x\") }",
      1,
    )
    check(
      root,
      token_estimates.rule,
      directory <> "count.gleam",
      "import gleam/string\npub fn a(text: String) { string.byte_size(text) / 4 }",
      1,
    )
  })
  let assert Ok(_) =
    simplifile.delete(root <> "/src/albedo/session/schema.gleam")
  let assert Ok(_) =
    simplifile.delete(
      root <> "/extensions/beta/src/albedo_ext_beta/schema.gleam",
    )
  Nil
}

/// The extensions that moved into packages, in the real checkout: the index
/// finds each one's sources, tables, constructors, capabilities and Erlang
/// bindings in its package as it did in albedo's `src/`.
fn real_extension_packages() -> Nil {
  let root = "../../"
  let checklist = "extensions/checklist/src/albedo_ext_checklist/"
  let assert Ok("checklist") = layout.extension_of(checklist <> "ledger.gleam")
  let assert Ok("checklist") =
    layout.extension_of("extensions/checklist/src/albedo_ext_checklist.gleam")
  let assert True =
    list.contains(index.workspace_packages(root), "extensions/checklist")
  use indexed <- index.scoped(root)
  let assert Ok("checklist") =
    dict.get(index.table_owners(indexed), "checklist_items")
  let assert ["checklist_items"] = index.declared_by(indexed, "checklist")
  let assert [#(_, Ok(["Inbox", "SessionState"]))] =
    index.extensions_in(indexed, "checklist")
  let assert [#(_, Ok(["Sessions", "Worktrees"]))] =
    index.extensions_in(indexed, "worktrees")
  let assert [#(_, Ok([]))] = index.extensions_in(indexed, "git")
  // Memory no longer has an Erlang FFI module, so neither name is owned.
  let assert Error(Nil) = index.native_owner(indexed, "albedo_ext_memory_ffi")
  let assert Error(Nil) = index.native_owner(indexed, "albedo_memory")
  Nil
}

/// The SDK in its package. An import of albedo's modules there is a compile
/// error, so no lint rule looks for one. A binding to a daemon Erlang module
/// is `albedo_package_external`'s to refuse, and the other rules follow the
/// SDK's module names into the package.
fn moved_sdk(root: String) -> Nil {
  write(
    root,
    "src/albedo/session/albedo_daemon_native.erl",
    "-module(albedo_daemon_native).",
  )
  check(
    root,
    package_external.rule,
    sdk <> "reach.gleam",
    "@external(erlang, \"albedo_daemon_native\", \"run\")\npub fn run() -> Nil\n",
    1,
  )
  // OTP, and yamerl's parser, which the SDK declares, stay allowed.
  check(
    root,
    package_external.rule,
    sdk <> "skills/frontmatter.gleam",
    "@external(erlang, \"yamerl_constr\", \"string\")\npub fn parse(text: String) -> a\n@external(erlang, \"application\", \"ensure_all_started\")\npub fn start(app: a) -> b\n",
    0,
  )
  check(
    root,
    core_extension_import.rule,
    sdk <> "reach.gleam",
    "import albedo_ext_demo/feature",
    0,
  )
  check(
    root,
    process_registration.rule,
    sdk <> "names.gleam",
    "@external(erlang, \"erlang\", \"register\")\npub fn register(name: a, pid: b) -> Bool\n",
    1,
  )
  check(
    root,
    clock.rule,
    sdk <> "timing.gleam",
    "@external(erlang, \"os\", \"system_time\")\npub fn now() -> Int\n",
    1,
  )
}

fn text_and_tokens(root: String) -> Nil {
  let strings = "import gleam/string\n"
  check(
    root,
    text_decisions.rule,
    helper <> "src/albedo_demo/words.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    1,
  )
  write(root, "packages/albedo_openai/gleam.toml", "name = \"albedo_openai\"\n")
  // An edge is a module path, so a provider wire in a package keeps its
  // exemption while another module in the same package is checked.
  check(
    root,
    text_decisions.rule,
    "packages/albedo_openai/src/albedo_openai/chat.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    0,
  )
  check(
    root,
    text_decisions.rule,
    "packages/albedo_openai/src/albedo_openai/request.gleam",
    strings <> "pub fn a(error: String) { string.contains(error, \"x\") }",
    1,
  )
  check(
    root,
    token_estimates.rule,
    helper <> "src/albedo_demo/count.gleam",
    strings <> "pub fn a(text: String) { string.byte_size(text) / 4 }",
    1,
  )
  // The owner, a package module, keeps its figure.
  check(
    root,
    token_estimates.rule,
    "packages/albedo_model/src/albedo_model/size.gleam",
    strings <> "pub fn a(text: String) { string.byte_size(text) / 4 }",
    0,
  )
}

fn clock_and_duplicate_paths(root: String) -> Nil {
  // Unscaled process timers and raw os_system_ms reads are caught outside
  // albedo_clock across qualified, aliased, and unqualified uses, while
  // sleep_forever stays allowed.
  check_errors(
    root,
    clock.rule,
    helper <> "src/albedo_demo/timers.gleam",
    "import albedo_clock\nimport gleam/erlang/process\npub fn wait(s) { process.sleep(1) process.send_after(s, 1, Nil) process.sleep_forever() albedo_clock.os_system_ms }",
    [
      #("process.sleep uses unscaled VM time", "process.sleep"),
      #("process.send_after uses unscaled VM time", "process.send_after"),
      #(
        "albedo_clock.os_system_ms bypasses the scaled clock",
        "albedo_clock.os_system_ms",
      ),
    ],
  )
  check_errors(
    root,
    clock.rule,
    helper <> "src/albedo_demo/timers_alias.gleam",
    "import albedo_clock as clk\nimport gleam/erlang/process as p\npub fn wait(s) { p.sleep(1) p.send_after(s, 1, Nil) clk.os_system_ms }",
    [
      #("process.sleep uses unscaled VM time", "p.sleep"),
      #("process.send_after uses unscaled VM time", "p.send_after"),
      #(
        "albedo_clock.os_system_ms bypasses the scaled clock",
        "clk.os_system_ms",
      ),
    ],
  )
  check_errors(
    root,
    clock.rule,
    helper <> "src/albedo_demo/timers_unqualified.gleam",
    "import albedo_clock.{os_system_ms}\nimport gleam/erlang/process.{send_after, sleep, sleep_forever}\npub fn wait(s) { sleep(1) send_after(s, 1, Nil) sleep_forever() os_system_ms }",
    [
      #(
        "albedo_clock.os_system_ms bypasses the scaled clock",
        "import albedo_clock.{os_system_ms}",
      ),
      #(
        "process.send_after uses unscaled VM time",
        "import gleam/erlang/process.{send_after, sleep, sleep_forever}",
      ),
      #(
        "process.sleep uses unscaled VM time",
        "import gleam/erlang/process.{send_after, sleep, sleep_forever}",
      ),
    ],
  )
  // Session deadlines can schedule an unscaled message, but cannot sleep
  // or bypass the clock owner.
  check(
    root,
    clock.rule,
    "src/albedo/session/actor/coordinator.gleam",
    "import albedo_clock\nimport gleam/erlang/process\npub fn wait(s) { let _ = process.send_after(s, 1, Nil) albedo_clock.system_ms() }",
    0,
  )
  check_errors(
    root,
    clock.rule,
    "src/albedo/session/actor/coordinator.gleam",
    "import albedo_clock\nimport gleam/erlang/process\npub fn wait() { process.sleep(1) albedo_clock.os_system_ms() }",
    [
      #("process.sleep uses unscaled VM time", "process.sleep"),
      #(
        "albedo_clock.os_system_ms bypasses the scaled clock",
        "albedo_clock.os_system_ms",
      ),
    ],
  )

  // Identical test and src sources must not hide a src/ finding behind test/,
  // and an exempt src/ module stays exempt even with a test/ twin.
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  check_twin(
    root,
    clock.rule,
    "apps/albedo/test/albedo/dup_clock_test.gleam",
    "apps/albedo/src/albedo/dup_clock.gleam",
    "import gleam/erlang/process\npub fn wait() { process.sleep(1) }",
    1,
  )
  check_twin(
    root,
    clock.rule,
    "apps/albedo/test/albedo/session/actor/coordinator_test.gleam",
    "apps/albedo/src/albedo/session/actor/coordinator.gleam",
    "import gleam/erlang/process\npub fn wait(s) { process.send_after(s, 1, Nil) }",
    0,
  )
  check_twin(
    root,
    text_decisions.rule,
    "apps/albedo/test/albedo/dup_text_test.gleam",
    "apps/albedo/src/albedo/dup_text.gleam",
    "import gleam/string\npub fn check(error: String) { string.contains(error, \"x\") }",
    1,
  )
  check_twin(
    root,
    text_scalars.rule,
    "apps/albedo/test/albedo/dup_scalars_test.gleam",
    "apps/albedo/src/albedo/dup_scalars.gleam",
    "import gleam/string\npub fn cut(text: String) { string.slice(text, 0, 5) }",
    1,
  )
  check_twin(
    root,
    token_estimates.rule,
    "apps/albedo/test/albedo/dup_tokens_test.gleam",
    "apps/albedo/src/albedo/dup_tokens.gleam",
    "import gleam/string\npub fn count(text: String) { string.byte_size(text) / 4 }",
    1,
  )
}

fn clock_shadowing(root: String) -> Nil {
  let path = helper <> "src/albedo_demo/shadow.gleam"
  // A local sharing an import's qualifier does not hide the module: Gleam
  // falls back to the module when the local's type lacks the field, and the
  // lint cannot see types, so every such access counts.
  check_errors(
    root,
    clock.rule,
    path,
    "import gleam/erlang/process\npub fn wait(process: Int) { #(process, process.sleep(1)) }",
    [#("process.sleep uses unscaled VM time", "process.sleep")],
  )
  check_errors(
    root,
    clock.rule,
    path,
    "import albedo_clock as clock\npub fn f(make) {\n  let clock = make()\n  clock.os_system_ms\n}",
    [
      #(
        "albedo_clock.os_system_ms bypasses the scaled clock",
        "clock.os_system_ms",
      ),
    ],
  )
}

fn clock_unvisited_positions(root: String) -> Nil {
  let path = helper <> "src/albedo_demo/messages.gleam"
  let finding = #(
    "albedo_clock.os_system_ms bypasses the scaled clock",
    "albedo_clock.os_system_ms",
  )
  // glinter's expression visitors skip assert messages, let assert messages,
  // and constant values, so the rule walks every expression itself.
  check_errors(
    root,
    clock.rule,
    path,
    "import albedo_clock\nimport gleam/int\npub fn f(ok) { assert ok as int.to_string(albedo_clock.os_system_ms()) }",
    [finding],
  )
  check_errors(
    root,
    clock.rule,
    path,
    "import albedo_clock\nimport gleam/int\npub fn f(r) { let assert Ok(_) = r as int.to_string(albedo_clock.os_system_ms()) }",
    [finding],
  )
  check_errors(
    root,
    clock.rule,
    path,
    "import albedo_clock\npub const now = albedo_clock.os_system_ms",
    [finding],
  )
}

fn glinter_test_ignores_and_twins(root: String) -> Nil {
  let assert Ok(root_toml) = simplifile.read("../../apps/albedo/gleam.toml")
  let assert Ok(review_toml) =
    simplifile.read("../../test/manual/glinter-review.toml")
  let assert Ok(all_toml) =
    simplifile.read("../../test/manual/glinter-all.toml")

  let twin_root = root <> "/glinter-twins"
  write(twin_root, "gleam.toml", root_toml)
  write(twin_root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(twin_root, "packages/foo/gleam.toml", "name = \"foo\"\n")
  let violating =
    "import gleam/erlang/process\n\npub fn wait() -> Nil {\n  process.sleep(1)\n}\n"
  write(twin_root, "apps/albedo/src/albedo/x.gleam", violating)
  write(twin_root, "apps/albedo/test/x_test.gleam", violating)
  write(twin_root, "packages/foo/src/foo/x.gleam", violating)
  write(twin_root, "packages/foo/test/x_test.gleam", violating)
  // A test/ directory nested under src/ is production code, not exempt.
  write(twin_root, "packages/foo/src/foo/test/probe.gleam", violating)

  let twin_result = {
    use indexed <- index.scoped(twin_root)
    glinter.run_with_args(
      args: ["--project", twin_root, "--format", "text"],
      extra_rules: all_project_rules(indexed),
    )
  }
  let assert 1 = twin_result.exit_code
  let assert True =
    string.contains(
      twin_result.output,
      "apps/albedo/src/albedo/x.gleam:4: [error] albedo_clock: process.sleep uses unscaled VM time",
    )
  let assert True =
    string.contains(
      twin_result.output,
      "packages/foo/src/foo/x.gleam:4: [error] albedo_clock: process.sleep uses unscaled VM time",
    )
  let assert True =
    string.contains(
      twin_result.output,
      "packages/foo/src/foo/test/probe.gleam:4: [error] albedo_clock: process.sleep uses unscaled VM time",
    )
  let assert False = string.contains(twin_result.output, "x_test.gleam")

  let profiles = [root_toml, review_toml, all_toml]
  check_exempt_profiles(root, profiles)
  check_nested_profiles(root, profiles, violating)
}

fn check_exempt_profiles(root: String, profiles: List(String)) -> Nil {
  // An exempt src/ + test/ twin and test files breaking every src/-only rule
  // get 0 errors across the default, review, and audit profiles.
  let exempt_root = root <> "/glinter-exempt"
  write(exempt_root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(exempt_root, "packages/foo/gleam.toml", "name = \"foo\"\n")
  write(
    exempt_root,
    "packages/albedo_clock/gleam.toml",
    "name = \"albedo_clock\"\n",
  )
  write(
    exempt_root,
    "extensions/alpha/gleam.toml",
    "name = \"albedo_ext_alpha\"\n",
  )
  write(
    exempt_root,
    "packages/albedo_clock/src/albedo_clock.gleam",
    "import gleam/erlang/process\n\npub fn main() -> Nil {\n  process.sleep(1)\n}\n",
  )
  write(
    exempt_root,
    "packages/albedo_clock/test/albedo_clock_test.gleam",
    "import gleam/erlang/process\n\npub fn main() -> Nil {\n  process.sleep(1)\n}\n",
  )
  let test_only_violations =
    string.join(
      [
        "import albedo/session",
        "import albedo_ext_alpha/feature",
        "import albedo_ext_beta/feature as beta_feature",
        "import albedo_file",
        "import albedo_http",
        "import albedo_sdk/http_api as sdk_http_api",
        "import albedo_sdk/store",
        "import envoy",
        "import gleam/erlang/atom",
        "import gleam/erlang/process",
        "import gleam/httpc",
        "import gleam/string",
        "import simplifile",
        "import sqlight",
        "",
        "@external(erlang, \"erlang\", \"register\")",
        "fn register_raw(name: String, pid: Int) -> Bool",
        "",
        "@external(erlang, \"os\", \"getenv\")",
        "fn env_raw(name: String) -> String",
        "",
        "@external(erlang, \"os\", \"cmd\")",
        "fn os_cmd_raw(command: String) -> String",
        "",
        "@external(erlang, \"erlang\", \"term_to_binary\")",
        "fn term_raw(value: a) -> BitArray",
        "",
        "@external(erlang, \"unicode\", \"characters_to_binary\")",
        "fn unicode_raw(value: String) -> String",
        "",
        "@external(erlang, \"logger\", \"error\")",
        "fn logger_raw(message: String) -> Nil",
        "",
        "@external(erlang, \"erlang\", \"binary_to_atom\")",
        "fn atom_raw(name: String) -> atom.Atom",
        "",
        "@external(erlang, \"erlang\", \"get\")",
        "fn dict_raw(key: String) -> String",
        "",
        "@external(erlang, \"atomics\", \"new\")",
        "fn atomics_raw(size: Int, options: List(Nil)) -> a",
        "",
        "@external(erlang, \"erlang\", \"unique_integer\")",
        "fn unique_raw() -> Int",
        "",
        "@external(erlang, \"base64\", \"decode\")",
        "fn base64_raw(data: String) -> BitArray",
        "",
        "fn estimate_size(text: String) -> Int {",
        "  string.byte_size(text) / 4",
        "}",
        "",
        "fn check_sql() -> String {",
        "  \"SELECT * FROM sessions\"",
        "}",
        "",
        "pub fn main(conn: sqlight.Connection) -> #(",
        "  Bool,",
        "  Int,",
        "  Int,",
        "  String,",
        "  Bool,",
        "  String,",
        "  String,",
        "  BitArray,",
        "  String,",
        "  Nil,",
        "  String,",
        "  atom.Atom,",
        "  atom.Atom,",
        "  c,",
        "  Int,",
        "  BitArray,",
        "  a,",
        "  b,",
        "  Nil,",
        "  Result(Nil, sqlight.Error),",
        "  Result(String, albedo_file.ContainedError),",
        "  albedo_http.Options,",
        "  sdk_http_api.Failure,",
        ") {",
        "  let error = \"boom\"",
        "  #(",
        "    error == \"boom\",",
        "    string.length(\"abc\"),",
        "    estimate_size(\"abc\"),",
        "    check_sql(),",
        "    register_raw(\"name\", 1),",
        "    env_raw(\"HOME\"),",
        "    os_cmd_raw(\"true\"),",
        "    term_raw(1),",
        "    unicode_raw(\"abc\"),",
        "    logger_raw(\"err\"),",
        "    dict_raw(\"k\"),",
        "    atom_raw(error),",
        "    atom.create(error),",
        "    atomics_raw(1, []),",
        "    unique_raw(),",
        "    base64_raw(\"YQ==\"),",
        "    feature.run(),",
        "    store.empty(),",
        "    process.sleep(1),",
        "    sqlight.close(conn),",
        "    albedo_file.resolve_within(\"/tmp\", \"a\"),",
        "    albedo_http.options(),",
        "    sdk_http_api.Failure(500, \"test\", \"test\"),",
        "  )",
        "}",
        "",
      ],
      "\n",
    )
  write(exempt_root, "apps/albedo/test/x_test.gleam", test_only_violations)
  write(exempt_root, "packages/foo/test/x_test.gleam", test_only_violations)
  write(exempt_root, "extensions/alpha/test/x_test.gleam", test_only_violations)
  write(exempt_root, "tools/lint/test/x_test.gleam", test_only_violations)

  list.each(profiles, fn(toml) {
    write(exempt_root, "gleam.toml", toml)
    let result = {
      use indexed <- index.scoped(exempt_root)
      glinter.run_with_args(
        args: ["--project", exempt_root, "--format", "text"],
        extra_rules: all_project_rules(indexed),
      )
    }
    case
      result.exit_code == 0
      && !string.contains(result.output, "x_test.gleam")
      && !string.contains(result.output, "albedo_clock")
    {
      True -> Nil
      False -> {
        io.println_error("unexpected glinter output:\n" <> result.output)
        panic as "unexpected glinter findings"
      }
    }
  })
}

fn check_nested_profiles(
  root: String,
  profiles: List(String),
  violating: String,
) -> Nil {
  // Every profile still checks a test/ directory nested under src/, and
  // keeps albedo_package_external on a package's top-level test/ directory.
  let nested_root = root <> "/glinter-nested"
  write(
    nested_root,
    "extensions/demo/gleam.toml",
    "name = \"albedo_ext_demo\"\n",
  )
  write(
    nested_root,
    "extensions/demo/src/albedo_ext_demo/test/probe.gleam",
    violating,
  )
  let foreign_test = "extensions/demo/test/foreign_test.gleam"
  write(
    nested_root,
    foreign_test,
    "@external(erlang, \"not_a_dependency_module\", \"f\")\nfn f() -> Nil\n\npub fn main() -> Nil {\n  f()\n}\n",
  )
  let bare_nolint_test = "tools/lint/test/bare_nolint_test.gleam"
  write(
    nested_root,
    bare_nolint_test,
    "// nolint: avoid_panic\npub fn main() -> Nil {\n  Nil\n}\n",
  )
  list.each(profiles, fn(toml) {
    write(nested_root, "gleam.toml", toml)
    let result = {
      use indexed <- index.scoped(nested_root)
      glinter.run_with_args(
        args: ["--project", nested_root, "--format", "text"],
        extra_rules: all_project_rules(indexed),
      )
    }
    case
      string.contains(
        result.output,
        "extensions/demo/src/albedo_ext_demo/test/probe.gleam:4: ",
      )
      && string.contains(result.output, "albedo_clock: process.sleep")
    {
      True -> Nil
      False -> {
        io.println_error("missing nested finding:\n" <> result.output)
        panic as "nested test/ directory was not checked"
      }
    }
    let foreign_binding =
      string.split(result.output, "\n")
      |> list.any(fn(line) {
        string.starts_with(line, foreign_test <> ":")
        && string.contains(line, "albedo_package_external")
      })
    case foreign_binding {
      True -> Nil
      False -> {
        io.println_error("missing test binding finding:\n" <> result.output)
        panic as "albedo_package_external skipped a top-level test/ directory"
      }
    }
    let missing_nolint_reason =
      string.split(result.output, "\n")
      |> list.any(fn(line) {
        string.starts_with(line, bare_nolint_test <> ":")
        && string.contains(line, "albedo_nolint_reason")
      })
    case missing_nolint_reason {
      True -> Nil
      False -> {
        io.println_error(
          "missing nolint reason finding in tools test:\n" <> result.output,
        )
        panic as "albedo_nolint_reason skipped a top-level test/ directory"
      }
    }
  })
}

fn all_project_rules(indexed: index.Index) -> List(rule.Rule) {
  [
    text_scalars.rule(indexed),
    text_decisions.rule(indexed),
    token_estimates.rule(indexed),
    atomics_owner.rule(indexed),
    base64_owner.rule(indexed),
    clock.rule(indexed),
    dynamic_atom.rule(indexed),
    env_owner.rule(indexed),
    logging_owner.rule(indexed),
    os_owner.rule(indexed),
    process_local_owner.rule(indexed),
    term_codec.rule(indexed),
    unicode_owner.rule(indexed),
    unique_integer_owner.rule(indexed),
    extension_external.rule(indexed),
    extension_isolation.rule(indexed),
    core_extension_import.rule(indexed),
    core_layers.rule(indexed),
    process_registration.rule(indexed),
    package_external.rule(indexed),
    package_layers.rule(indexed),
    banned_stdlib.rule(indexed),
    extension_raw_store.rule(indexed),
    table_ownership.rule(indexed),
    table_ownership.runtime_sql_rule(indexed),
    extension_capability.rule(indexed),
    nolint_reason.rule(),
    sqlite_close.rule(indexed),
    resolve_within.rule(indexed),
    http_options.rule(indexed),
    refusal_owner.rule(indexed),
    unused_exports.rule(indexed),
  ]
}

fn check_twin(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  twin_path: String,
  src_path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, twin_path, source)
  check(root, make_rule, src_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

/// The capability table comes from the SDK's source wherever it lives, and
/// missing metadata is an error rather than an empty table. The real SDK is
/// the package `albedo_sdk`; the same sources under albedo's `src/`, where
/// they lived before, give the same table.
fn capability_table_moves() -> Nil {
  let real =
    index.workspace_packages("../../")
    |> list.map(fn(package) { package <> "/src" })
    |> list.flat_map(fn(directory) {
      let assert Ok(paths) = simplifile.get_files("../../" <> directory)
      paths
    })
    |> list.filter_map(fn(path) {
      case string.ends_with(path, ".gleam"), simplifile.read(path) {
        True, Ok(text) -> Ok(#(string.drop_start(path, 6), text))
        _, _ -> Error(Nil)
      }
    })
  let capability = sdk <> "capability.gleam"
  let assert True = list.any(real, fn(file) { file.0 == capability })
  let unmoved =
    list.map(real, fn(file) {
      case string.starts_with(file.0, "packages/albedo_sdk/src/") {
        True -> #(
          string.drop_start(file.0, string.length("packages/albedo_sdk/")),
          file.1,
        )
        False -> file
      }
    })
  let assert Ok(table) = capability_table.load(real)
  let assert Ok(in_core) = capability_table.load(unmoved)
  let assert True =
    capability_table.Table(..in_core, sources: table.sources) == table
  let assert Error(_) =
    capability_table.load(list.filter(real, fn(file) { file.0 != capability }))
  let assert Error(_) =
    capability_table.load([#(capability, "pub const fields = []\n")])
  Nil
}

/// Check a source written at a path relative to the fixture root, then
/// remove it.
fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, path, source)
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

fn check_errors(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(make_rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  let actual =
    errors
    |> list.sort(fn(a, b) {
      let sa = rule.error_location(a)
      let sb = rule.error_location(b)
      order.break_tie(
        int.compare(sa.start, sb.start),
        int.compare(sa.end, sb.end),
      )
    })
    |> list.map(fn(err) {
      #(rule.error_message(err), slice_span(source, rule.error_location(err)))
    })
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> string.inspect(expected)
        <> ", found "
        <> string.inspect(actual),
      )
      panic as "unexpected findings"
    }
  }
}

fn slice_span(source: String, span: glance.Span) -> String {
  let bytes = bit_array.from_string(source)
  case bit_array.slice(bytes, span.start, span.end - span.start) {
    Ok(sliced) ->
      case bit_array.to_string(sliced) {
        Ok(text) -> text
        Error(_) -> ""
      }
    Error(_) -> ""
  }
}

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
