//// Parser-based tests for `albedo_refusal_owner`: only `albedo/platform/refusal` and
//// `albedo/http/http_api` may construct `albedo_sdk/http_api.Failure` inside
//// `apps/albedo/src/`.

import albedo_lint/index
import albedo_lint/rules/quality/refusal_owner
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

const core = "apps/albedo/src/albedo/http/fixture.gleam"

const refusal_owner_path = "apps/albedo/src/albedo/platform/refusal.gleam"

const http_api_owner_path = "apps/albedo/src/albedo/http/http_api.gleam"

const sdk = "packages/albedo_sdk/src/albedo_sdk/fixture.gleam"

const ext = "extensions/demo/src/albedo_ext_demo/fixture.gleam"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check `albedo_refusal_owner` against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  list.each(
    [
      #("apps/albedo", "albedo"),
      #("packages/albedo_sdk", "albedo_sdk"),
      #("packages/albedo_demo", "albedo_demo"),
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
  construction_forms(root)
  allowed_uses(root)
  scope_and_owners(root)
  twins(root)
}

fn construction_forms(root: String) -> Nil {
  let default_qualified =
    "import albedo_sdk/http_api\npub fn fail() -> http_api.Failure {\n  http_api.Failure(400, \"bad\", \"detail\")\n}\n"
  let aliased =
    "import albedo_sdk/http_api as sdk_http_api\npub fn fail() -> sdk_http_api.Failure {\n  sdk_http_api.Failure(503, \"down\", \"detail\")\n}\n"
  let unqualified =
    "import albedo_sdk/http_api.{Failure}\npub fn fail() {\n  Failure(409, \"conflict\", \"detail\")\n}\n"
  let unqualified_alias =
    "import albedo_sdk/http_api.{Failure as ApiFailure}\npub fn fail() {\n  ApiFailure(409, \"conflict\", \"detail\")\n}\n"
  let discarded_module_alias =
    "import albedo_sdk/http_api.{Failure} as _\npub fn fail() {\n  Failure(409, \"conflict\", \"detail\")\n}\n"
  let value_ref =
    "import albedo_sdk/http_api as sdk_http_api\nimport gleam/list\npub fn make(xs) {\n  list.map(xs, fn(_) { sdk_http_api.Failure })\n}\n"
  let const_ref =
    "import albedo_sdk/http_api as sdk_http_api\npub const builder = sdk_http_api.Failure\n"
  let unqualified_const_ref =
    "import albedo_sdk/http_api.{Failure}\npub const builder = Failure\n"
  let capture_pipe =
    "import albedo_sdk/http_api as sdk_http_api\npub fn fail(msg: String) {\n  msg |> sdk_http_api.Failure(503, \"down\", _)\n}\n"
  let unqualified_capture =
    "import albedo_sdk/http_api.{Failure}\npub fn fail(msg: String) {\n  msg |> Failure(503, \"down\", _)\n}\n"
  let record_update_qualified =
    "import albedo_sdk/http_api as sdk_http_api\npub fn tweak(f: sdk_http_api.Failure) {\n  sdk_http_api.Failure(..f, detail: \"new\")\n}\n"
  let record_update_unqualified =
    "import albedo_sdk/http_api.{Failure}\npub fn tweak(f) {\n  Failure(..f, detail: \"new\")\n}\n"
  let record_update_unqualified_alias =
    "import albedo_sdk/http_api.{Failure as ApiFailure}\npub fn tweak(f) {\n  ApiFailure(..f, detail: \"new\")\n}\n"
  let assert_message =
    "import albedo_sdk/http_api as sdk_http_api\npub fn check(ok: Bool) {\n  assert ok as sdk_http_api.Failure(500, \"a\", \"b\").detail\n}\n"
  let let_assert_message =
    "import albedo_sdk/http_api as sdk_http_api\npub fn check(r) {\n  let assert Ok(v) = r as sdk_http_api.Failure(500, \"a\", \"b\").detail\n  v\n}\n"
  let case_guard =
    "import albedo_sdk/http_api as sdk_http_api\npub fn check(x) {\n  case x {\n    y if y == sdk_http_api.Failure(400, \"a\", \"b\") -> True\n    _ -> False\n  }\n}\n"

  check(root, core, default_qualified, 1)
  check(root, core, aliased, 1)
  check(root, core, unqualified, 1)
  check(root, core, unqualified_alias, 1)
  check(root, core, discarded_module_alias, 1)
  check(root, core, value_ref, 1)
  check(root, core, const_ref, 1)
  check(root, core, unqualified_const_ref, 1)
  check(root, core, capture_pipe, 1)
  check(root, core, unqualified_capture, 1)
  check(root, core, record_update_qualified, 1)
  check(root, core, record_update_unqualified, 1)
  check(root, core, record_update_unqualified_alias, 1)
  check(root, core, assert_message, 1)
  check(root, core, let_assert_message, 1)
  check(root, core, case_guard, 1)
}

fn allowed_uses(root: String) -> Nil {
  let pattern_match_qualified =
    "import albedo_sdk/http_api as sdk_http_api\npub fn status(err: sdk_http_api.Failure) -> Int {\n  case err {\n    sdk_http_api.Failure(status:, ..) -> status\n  }\n}\n"
  let pattern_match_let =
    "import albedo_sdk/http_api as sdk_http_api\npub fn code(err: sdk_http_api.Failure) -> String {\n  let sdk_http_api.Failure(_, code, _) = err\n  code\n}\n"
  let pattern_match_unqualified =
    "import albedo_sdk/http_api.{type Failure, Failure}\npub fn status(err: Failure) -> Int {\n  case err {\n    Failure(status:, ..) -> status\n  }\n}\n"
  let type_annotation_only =
    "import albedo_sdk/http_api as sdk_http_api\npub type Wrap {\n  Wrap(sdk_http_api.Failure)\n}\npub fn id(err: sdk_http_api.Failure) -> Result(Nil, sdk_http_api.Failure) {\n  Error(err)\n}\n"
  let helpers_only =
    "import albedo_sdk/http_api as sdk_http_api\npub fn bad(msg: String) -> sdk_http_api.Failure {\n  sdk_http_api.invalid(msg)\n}\npub fn show(err: sdk_http_api.Failure) {\n  sdk_http_api.problem(err)\n}\n"
  let unrelated_module =
    "import albedo/observation/events as view\nimport other.{Failure}\npub fn make() {\n  #(view.Failure(None, view.SessionError, \"x\"), Failure(\"y\"))\n}\n"
  let unrelated_same_alias =
    "import albedo_sdk/http_api as sdk_http_api\nimport other as http_api\npub fn make(err: sdk_http_api.Failure) {\n  #(err, http_api.Failure(\"not sdk\"))\n}\n"
  let discarded_alias_other =
    "import albedo_sdk/http_api.{type Failure} as _\nimport other as http_api\npub fn make(err: Failure) {\n  #(err, http_api.Failure(\"not sdk\"))\n}\n"
  let local_type =
    "import albedo_sdk/http_api as sdk_http_api\npub type Failure {\n  Failure(String)\n}\npub fn make(err: sdk_http_api.Failure) {\n  #(err, Failure(\"local\"))\n}\n"

  check(root, core, pattern_match_qualified, 0)
  check(root, core, pattern_match_let, 0)
  check(root, core, pattern_match_unqualified, 0)
  check(root, core, type_annotation_only, 0)
  check(root, core, helpers_only, 0)
  check(root, core, unrelated_module, 0)
  check(root, core, unrelated_same_alias, 0)
  check(root, core, discarded_alias_other, 0)
  check(root, core, local_type, 0)
}

fn scope_and_owners(root: String) -> Nil {
  let violation =
    "import albedo_sdk/http_api as sdk_http_api\npub fn fail() -> sdk_http_api.Failure {\n  sdk_http_api.Failure(503, \"down\", \"detail\")\n}\n"

  // Exempt owners in apps/albedo/src (and bare src/ in scratch projects).
  check(root, refusal_owner_path, violation, 0)
  check(root, http_api_owner_path, violation, 0)
  check(root, "src/albedo/platform/refusal.gleam", violation, 0)
  check(root, "src/albedo/http/http_api.gleam", violation, 0)

  // Non-exempt core modules (including lookalikes, non-HTTP modules, and
  // nested test/ under src/).
  check(root, "apps/albedo/src/albedo/refusal_extra.gleam", violation, 1)
  check(root, "apps/albedo/src/albedo/http/http_api_extra.gleam", violation, 1)
  check(root, "apps/albedo/src/albedo/http/http_api/sub.gleam", violation, 1)
  check(root, "apps/albedo/src/albedo/observation/events.gleam", violation, 1)
  check(root, "apps/albedo/src/albedo/lifecycle/server.gleam", violation, 1)
  check(root, "apps/albedo/src/albedo/http/test/probe.gleam", violation, 1)
  check(root, "src/albedo/http/other.gleam", violation, 1)

  // Extensions, SDK, other workspace packages, and top-level tests are outside
  // the rule's scope.
  check(root, ext, violation, 0)
  check(root, sdk, violation, 0)
  check(root, "packages/albedo_demo/src/albedo_demo/x.gleam", violation, 0)
  check(root, "apps/albedo/test/albedo/http/foo_test.gleam", violation, 0)
}

fn twins(root: String) -> Nil {
  let violation =
    "import albedo_sdk/http_api as sdk_http_api\npub fn fail() -> sdk_http_api.Failure {\n  sdk_http_api.Failure(503, \"down\", \"detail\")\n}\n"

  // Identical source in an owner, an extension, or test/ must never mask a
  // finding in a non-exempt core module.
  check_twin(root, refusal_owner_path, core, violation, 1)
  check_twin(root, http_api_owner_path, core, violation, 1)
  check_twin(root, ext, core, violation, 1)
  check_twin(root, sdk, core, violation, 1)
  check_twin(
    root,
    "apps/albedo/test/albedo/http/twin_test.gleam",
    core,
    violation,
    1,
  )
}

fn check_twin(
  root: String,
  twin_path: String,
  src_path: String,
  source: String,
  count: Int,
) -> Nil {
  write_file(root, twin_path, source)
  check(root, src_path, source, count)
  let assert Ok(_) = simplifile.delete(root <> "/" <> twin_path)
  Nil
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  write_file(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(refusal_owner.rule(indexed), module, source)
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
