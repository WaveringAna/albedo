//// Entry point for the parser-rule suites. Each suite owns a temporary fixture.

import albedo_lint/architecture/api_lockins_test
import albedo_lint/architecture/architecture_lockins_test
import albedo_lint/architecture/core_layers_test
import albedo_lint/architecture/extension_boundary_test
import albedo_lint/architecture/package_rules_test
import albedo_lint/architecture/unused_exports_test
import albedo_lint/ownership/file_owner_test
import albedo_lint/ownership/logging_owner_test
import albedo_lint/ownership/os_base64_owner_test
import albedo_lint/ownership/process_kill_test
import albedo_lint/ownership/process_local_owner_test
import albedo_lint/ownership/process_registration_test
import albedo_lint/ownership/runtime_ffi_owners_test
import albedo_lint/ownership/runtime_primitives_owner_test
import albedo_lint/quality/complexity_test
import albedo_lint/quality/http_json_object_test
import albedo_lint/quality/http_manual_decoder_test
import albedo_lint/quality/nolint_reason_test
import albedo_lint/quality/profile_parity_test
import albedo_lint/quality/refusal_owner_test
import albedo_lint/quality/test_sleep_test
import albedo_lint/quality/text_decisions_test
import albedo_lint/quality/token_estimates_test
import albedo_lint/safety/actor_call_test
import albedo_lint/safety/capability_rules_test
import albedo_lint/safety/dynamic_atom_test
import albedo_lint/safety/extension_spawn_test
import albedo_lint/safety/unchecked_cast_test
import albedo_lint/storage/storage_rules_test
import albedo_lint/storage/store_discipline_test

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
  http_manual_decoder_test.run(root <> "/http_manual_decoder_test")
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
