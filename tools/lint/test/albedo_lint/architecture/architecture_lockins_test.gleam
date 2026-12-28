//// Parses fixture modules and checks the real checkout against the three
//// zero-violation architectural lock-in rules:
//// - `albedo_extension_isolation`
//// - `albedo_package_layers`
//// - `albedo_banned_stdlib`

import albedo_lint/index
import albedo_lint/rules/architecture/extension_isolation
import albedo_lint/rules/architecture/package_layers
import albedo_lint/rules/safety/banned_stdlib
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check all three architectural lock-in rules against private fixtures and the
/// real checkout.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  extension_isolation_cases(root <> "/extension_isolation")
  package_layers_cases(root <> "/package_layers")
  banned_stdlib_cases(root <> "/banned_stdlib")
  real_checkout_zero_violations()
  Nil
}

fn extension_isolation_cases(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  let ext_src = "extensions/alpha/src/albedo_ext_alpha/feature.gleam"

  // Forbidden: importing another extension (top module or submodule) or core daemon.
  check(root, extension_isolation.rule, ext_src, "import albedo_ext_beta\n", 1)
  check(
    root,
    extension_isolation.rule,
    ext_src,
    "import albedo_ext_beta/helper as beta\n",
    1,
  )
  check(root, extension_isolation.rule, ext_src, "import albedo\n", 1)
  check(
    root,
    extension_isolation.rule,
    ext_src,
    "import albedo/session/registry\n",
    1,
  )
  check(
    root,
    extension_isolation.rule,
    ext_src,
    "import albedo\nimport albedo/http/http_api\nimport albedo_ext_beta\nimport albedo_ext_gamma/wire\n",
    4,
  )

  // Allowed: own extension modules, workspace packages, and external deps.
  check(
    root,
    extension_isolation.rule,
    ext_src,
    "import albedo_ext_alpha\nimport albedo_ext_alpha/helper\nimport albedo_sdk/extension\nimport albedo_lcm/graph\nimport albedo_http\nimport aws_sigv4\nimport gleam/list\nimport mist\n",
    0,
  )

  // Out of scope: extension tests, core daemon, and workspace packages.
  check(
    root,
    extension_isolation.rule,
    "extensions/alpha/test/feature_test.gleam",
    "import albedo/session\nimport albedo_ext_beta/helper\n",
    0,
  )
  check(
    root,
    extension_isolation.rule,
    "apps/albedo/src/albedo/assembly/composition/extensions.gleam",
    "import albedo_ext_alpha\nimport albedo_ext_beta\n",
    0,
  )
  check(
    root,
    extension_isolation.rule,
    "packages/albedo_sdk/src/albedo_sdk/sample.gleam",
    "import albedo/session\nimport albedo_ext_beta\n",
    0,
  )

  // Twin-file safety: an exempt test twin or an owning extension twin must not
  // hide a violation in another extension's source.
  check_pair(
    root,
    extension_isolation.rule,
    "extensions/alpha/test/twin_test.gleam",
    "extensions/alpha/src/albedo_ext_alpha/twin.gleam",
    "import albedo_ext_beta/helper\n",
    1,
  )
  check_pair(
    root,
    extension_isolation.rule,
    "extensions/alpha/src/albedo_ext_alpha/shared.gleam",
    "extensions/beta/src/albedo_ext_beta/shared.gleam",
    "import albedo_ext_alpha/helper\n",
    1,
  )
}

fn package_layers_cases(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Hard boundaries: no workspace package may import core daemon or extensions.
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/leak.gleam",
    "import albedo\nimport albedo/session/registry\n",
    2,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_lcm/src/albedo_lcm/leak.gleam",
    "import albedo_ext_lcm\nimport albedo_ext_lcm/ledger\n",
    2,
  )

  // Same-tier peer imports and upward imports are forbidden across all tiers.
  check(
    root,
    package_layers.rule,
    "packages/albedo_env/src/albedo_env/bad.gleam",
    "import albedo_protect\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/aws_sigv4/src/aws_sigv4/bad.gleam",
    "import aws_event_stream\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_protect/src/albedo_protect/bad.gleam",
    "import albedo_bytes\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_bytes/src/albedo_bytes/bad.gleam",
    "import albedo_clock\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_clock/src/albedo_clock/bad.gleam",
    "import albedo_process\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_http/src/albedo_http/bad.gleam",
    "import albedo_json\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_process/src/albedo_process/bad.gleam",
    "import albedo_file\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_file/src/albedo_file/bad.gleam",
    "import albedo_sqlite\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_model/src/albedo_model/bad.gleam",
    "import albedo_model_stream\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_model_stream/src/albedo_model_stream/bad.gleam",
    "import albedo_openai\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_anthropic/src/albedo_anthropic/bad.gleam",
    "import albedo_openai\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_openai/src/albedo_openai/bad.gleam",
    "import albedo_opencode\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_opencode/src/albedo_opencode/bad.gleam",
    "import albedo_sdk\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/bad.gleam",
    "import albedo_lcm\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_lcm/src/albedo_lcm/bad.gleam",
    "import albedo_rolling\n",
    1,
  )

  // Allowed: same-package imports, strictly downward tier imports, and external deps.
  check(
    root,
    package_layers.rule,
    "packages/albedo_protect/src/albedo_protect/ok.gleam",
    "import albedo_protect/internal\nimport gleam/list\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_bytes/src/albedo_bytes/ok.gleam",
    "import albedo_bytes/scalars\nimport albedo_protect\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_property/src/albedo_property/ok.gleam",
    "import albedo_clock\nimport albedo_env\nimport albedo_protect\nimport qcheck\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_model/src/albedo_model/ok.gleam",
    "import albedo_http\nimport albedo_json\nimport albedo_process\nimport albedo_protect\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_model_stream/src/albedo_model_stream/ok.gleam",
    "import albedo_clock\nimport albedo_http\nimport albedo_model\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_openai/src/albedo_openai/ok.gleam",
    "import albedo_bytes\nimport albedo_http\nimport albedo_json\nimport albedo_model\nimport albedo_model_stream\nimport albedo_sse\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_opencode/src/albedo_opencode/ok.gleam",
    "import albedo_model\nimport albedo_model_stream\nimport albedo_openai/request\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/ok.gleam",
    "import albedo_env\nimport albedo_file\nimport albedo_http\nimport albedo_model_stream\nimport albedo_openai\nimport albedo_sdk/storage\nimport mist\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_lcm/src/albedo_lcm/ok.gleam",
    "import albedo_clock\nimport albedo_lcm/graph\nimport albedo_model\nimport albedo_process\nimport albedo_sdk/storage\nimport albedo_sqlite\n",
    0,
  )

  // A generated root module belongs to its defining package even when
  // the module name differs. The same import must still fail upward.
  let runtime =
    write_fixture(
      root,
      "packages/albedo_wire/src/albedo_wire_schema.gleam",
      "pub fn accepts() { True }\n",
    )
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/client.gleam",
    "import albedo_wire_schema\n",
    0,
  )
  let source = "import albedo_wire_schema\n"
  let importer =
    write_fixture(
      root,
      "packages/albedo_json/src/albedo_json/leak.gleam",
      source,
    )
  {
    use indexed <- index.scoped_for_allowlists(root)
    let assert Ok(module) = glance.module(source)
    let assert [error] =
      rule.run_on_module(package_layers.rule(indexed), module, source)
    let assert True =
      string.contains(rule.error_message(error), "(albedo_wire, tier 3)")
  }
  let assert Ok(_) = simplifile.delete(importer)
  let assert Ok(_) = simplifile.delete(runtime)

  // Unclassified workspace packages participating in workspace imports are flagged.
  check(
    root,
    package_layers.rule,
    "packages/albedo_mystery/src/albedo_mystery.gleam",
    "import albedo_protect\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_mystery/src/albedo_mystery.gleam",
    "import albedo_mystery/helper\n",
    1,
  )
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/use_mystery.gleam",
    "import albedo_mystery/helper\n",
    1,
  )
  // An unclassified non-`albedo_` workspace package is also detected via index.
  let custom_toml =
    write_fixture(
      root,
      "packages/custom_lib/src/custom_lib.gleam",
      "pub fn id(value: a) -> a { value }\n",
    )
  check(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/use_custom.gleam",
    "import custom_lib\n",
    1,
  )
  let assert Ok(_) = simplifile.delete(custom_toml)
  // A standalone unclassified package with only external imports is unaffected.
  check(
    root,
    package_layers.rule,
    "packages/standalone_pkg/src/standalone_pkg.gleam",
    "import gleam/list\n",
    0,
  )

  // Out of scope: package tests, extensions, and apps.
  check(
    root,
    package_layers.rule,
    "packages/albedo_protect/test/protect_test.gleam",
    "import albedo/session\nimport albedo_ext_git\nimport albedo_sdk\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "extensions/demo/src/albedo_ext_demo.gleam",
    "import albedo_sdk\n",
    0,
  )
  check(
    root,
    package_layers.rule,
    "apps/albedo/src/albedo/session.gleam",
    "import albedo_sdk\n",
    0,
  )

  // Twin-file safety: an exempt test or higher-tier package with identical
  // source never hides a violation in a lower-tier package.
  check_pair(
    root,
    package_layers.rule,
    "packages/albedo_protect/test/twin_test.gleam",
    "packages/albedo_protect/src/albedo_protect/twin.gleam",
    "import albedo_clock\n",
    1,
  )
  check_pair(
    root,
    package_layers.rule,
    "packages/albedo_sdk/src/albedo_sdk/twin.gleam",
    "packages/albedo_protect/src/albedo_protect/twin.gleam",
    "import albedo_clock\n",
    1,
  )
}

fn banned_stdlib_cases(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  // Forbidden across apps/albedo/src, packages/*/src, and extensions/*/src.
  check(
    root,
    banned_stdlib.rule,
    "apps/albedo/src/albedo/session/leak.gleam",
    "import simplifile\nimport simplifile/internal as sf\nimport gleam/httpc\nimport gleam/httpc/internal\nimport envoy\nimport envoy/internal.{get}\n",
    6,
  )
  check(
    root,
    banned_stdlib.rule,
    "packages/albedo_file/src/albedo_file/leak.gleam",
    "import simplifile\n",
    1,
  )
  check(
    root,
    banned_stdlib.rule,
    "packages/albedo_http/src/albedo_http/leak.gleam",
    "import gleam/httpc\n",
    1,
  )
  check(
    root,
    banned_stdlib.rule,
    "packages/albedo_env/src/albedo_env/leak.gleam",
    "import envoy\n",
    1,
  )
  check(
    root,
    banned_stdlib.rule,
    "extensions/files/src/albedo_ext_files/leak.gleam",
    "import simplifile\nimport gleam/httpc\nimport envoy\n",
    3,
  )

  // Allowed: owning wrappers and lookalike module prefixes.
  check(
    root,
    banned_stdlib.rule,
    "apps/albedo/src/albedo/session/ok.gleam",
    "import albedo_env\nimport albedo_file\nimport albedo_http\nimport albedo_sdk/http\nimport envoy_helper\nimport gleam/http/request\nimport simplifile_helper\n",
    0,
  )

  // Out of scope: tools/*/src and all top-level test/ directories.
  check(
    root,
    banned_stdlib.rule,
    "tools/lint/src/albedo_lint/helper.gleam",
    "import simplifile\nimport gleam/httpc\nimport envoy\n",
    0,
  )
  check(
    root,
    banned_stdlib.rule,
    "tools/marmot/src/marmot/helper.gleam",
    "import simplifile\n",
    0,
  )
  check(
    root,
    banned_stdlib.rule,
    "apps/albedo/test/fs_test.gleam",
    "import simplifile\nimport gleam/httpc\nimport envoy\n",
    0,
  )
  check(
    root,
    banned_stdlib.rule,
    "packages/albedo_file/test/fs_test.gleam",
    "import simplifile\n",
    0,
  )
  check(
    root,
    banned_stdlib.rule,
    "extensions/files/test/fs_test.gleam",
    "import envoy\n",
    0,
  )

  // Twin-file safety: an exempt tool or test twin never hides a src/ violation.
  check_pair(
    root,
    banned_stdlib.rule,
    "tools/lint/src/albedo_lint/twin.gleam",
    "apps/albedo/src/albedo/twin.gleam",
    "import simplifile\n",
    1,
  )
  check_pair(
    root,
    banned_stdlib.rule,
    "apps/albedo/test/twin_test.gleam",
    "apps/albedo/src/albedo/twin.gleam",
    "import envoy\n",
    1,
  )
}

/// Real checkout: all three rules must report zero violations across every
/// first-party source module in apps/, packages/, and extensions/.
fn real_checkout_zero_violations() -> Nil {
  let root = "../../"
  use indexed <- index.scoped_for_allowlists(root)
  let rules = [
    extension_isolation.rule(indexed),
    package_layers.rule(indexed),
    banned_stdlib.rule(indexed),
  ]
  let source_files =
    index.workspace_packages(root)
    |> list.flat_map(fn(package) {
      case simplifile.get_files(root <> package <> "/src") {
        Ok(files) -> list.filter(files, string.ends_with(_, ".gleam"))
        Error(_) -> []
      }
    })
  let assert True = source_files != []
  let findings =
    list.flat_map(source_files, fn(path) {
      let assert Ok(source) = simplifile.read(path)
      let assert Ok(module) = glance.module(source)
      list.flat_map(rules, fn(active_rule) {
        rule.run_on_module(active_rule, module, source)
        |> list.map(fn(err) { #(path, rule.error_message(err)) })
      })
    })
  case findings {
    [] -> Nil
    _ -> {
      io.println_error(
        "unexpected real-checkout findings: " <> string.inspect(findings),
      )
      panic as "real checkout must have zero lock-in violations"
    }
  }
}

fn check(
  root: String,
  make_rule: fn(index.Index) -> rule.Rule,
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped_for_allowlists(root)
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
  use indexed <- index.scoped_for_allowlists(root)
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
      || workspace == "tools"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let name = case workspace {
        "extensions" -> "albedo_ext_" <> package
        _ -> package
      }
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> name <> "\"\n",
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
