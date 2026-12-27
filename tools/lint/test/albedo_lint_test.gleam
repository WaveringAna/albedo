//// Entry point for the parser-rule suites. Each suite owns a temporary fixture.

import albedo_lint/actor_call_test
import albedo_lint/api_lockins_test
import albedo_lint/architecture_lockins_test
import albedo_lint/capability_rules_test
import albedo_lint/complexity_test
import albedo_lint/core_layers_test
import albedo_lint/dynamic_atom_test
import albedo_lint/extension_boundary_test
import albedo_lint/extension_spawn_test
import albedo_lint/file_owner_test
import albedo_lint/http_json_object_test
import albedo_lint/logging_owner_test
import albedo_lint/nolint_reason_test
import albedo_lint/os_base64_owner_test
import albedo_lint/package_rules_test
import albedo_lint/process_kill_test
import albedo_lint/process_local_owner_test
import albedo_lint/process_registration_test
import albedo_lint/profile_parity_test
import albedo_lint/refusal_owner_test
import albedo_lint/runtime_ffi_owners_test
import albedo_lint/runtime_primitives_owner_test
import albedo_lint/storage_rules_test
import albedo_lint/store_discipline_test
import albedo_lint/test_sleep_test
import albedo_lint/text_decisions_test
import albedo_lint/token_estimates_test
import albedo_lint/unchecked_cast_test
import albedo_lint/unused_exports_test

import argv
import gleam/int
import simplifile

/// Run every rule suite with an isolated temporary fixture.
pub fn main() -> Nil {
  let parent = case argv.load().arguments {
    [directory] -> directory
    _ -> "/tmp"
  }
  let root =
    parent <> "/albedo-lint-" <> int.to_string(int.random(1_000_000_000_000))
  let assert Ok(_) = simplifile.create_directory(root)
  extension_boundary_test.run(root <> "/extension_boundary_test")
  package_rules_test.run(root <> "/package_rules_test")
  process_registration_test.run(root <> "/process_registration_test")
  runtime_ffi_owners_test.run(root <> "/runtime_ffi_owners_test")
  runtime_primitives_owner_test.run(root <> "/runtime_primitives_owner_test")
  storage_rules_test.run(root <> "/storage_rules_test")
  capability_rules_test.run(root <> "/capability_rules_test")
  text_decisions_test.run(root <> "/text_decisions_test")
  token_estimates_test.run(root <> "/token_estimates_test")
  file_owner_test.run(root <> "/file_owner_test")
  http_json_object_test.run(root <> "/http_json_object_test")
  logging_owner_test.run(root <> "/logging_owner_test")
  os_base64_owner_test.run(root <> "/os_base64_owner_test")
  process_kill_test.run(root <> "/process_kill_test")
  process_local_owner_test.run(root <> "/process_local_owner_test")
  store_discipline_test.run(root <> "/store_discipline_test")
  test_sleep_test.run(root <> "/test_sleep_test")
  unchecked_cast_test.run(root <> "/unchecked_cast_test")
  dynamic_atom_test.run(root <> "/dynamic_atom_test")
  nolint_reason_test.run()
  complexity_test.run()
  api_lockins_test.run(root <> "/api_lockins_test")
  actor_call_test.run(root <> "/actor_call_test")
  extension_spawn_test.run(root <> "/extension_spawn_test")
  refusal_owner_test.run(root <> "/refusal_owner_test")
  core_layers_test.run(root <> "/core_layers_test")
  architecture_lockins_test.run(root <> "/architecture_lockins_test")
  unused_exports_test.run(root <> "/unused_exports_test")
  profile_parity_test.run(root <> "/profile_parity_test")
  let assert Ok(_) = simplifile.delete(root)
  Nil
}
