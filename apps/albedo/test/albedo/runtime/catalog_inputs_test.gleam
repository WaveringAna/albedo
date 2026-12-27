//// Session prompt metadata selects whether legacy SYSTEM.md participates in
//// the catalog input key: no main prompt means file edits invalidate it;
//// an explicit main prompt means those edits are irrelevant.

import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/runtime/catalog
import albedo/session
import albedo/support/turn_harness as h
import albedo_file
import albedo_property
import albedo_sdk/compaction_prompt
import albedo_sdk/prompts
import gleam/option.{type Option, None, Some}
import qcheck

fn write_system(harness: h.Harness, value: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(harness.workspace <> "/SYSTEM.md", <<value:utf8>>)
  Nil
}

fn bind(
  harness: h.Harness,
  value: Option(prompts.PromptSet),
  assistant_name: Option(String),
) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: None,
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: Some(value),
        assistant_name: Some(assistant_name),
        live_output: None,
      ),
      None,
    )
  Nil
}

fn input_key(
  harness: h.Harness,
  inventory: catalog.Inventory,
) -> catalog.Inputs {
  let assert Ok(inputs) = catalog.inputs(harness.home, inventory, harness.id)
  inputs
}

pub fn system_file_fingerprint_follows_prompt_override_mode_test() -> Nil {
  let harness = h.start([], [])
  let inventory = runtime.inventory(harness.host)
  let compaction =
    compaction_prompt.Policy(
      compaction_prompt.Augment,
      "Keep summary notes precise.",
    )
  albedo_property.run(
    8,
    qcheck.string_from(qcheck.printable_ascii_codepoint()),
    fn(suffix) {
      bind(
        harness,
        Some(prompts.PromptSet(None, Some(compaction), [])),
        Some("File-backed Guide"),
      )
      write_system(harness, "SYSTEM_A" <> suffix)
      let compaction_before = input_key(harness, inventory)
      write_system(harness, "SYSTEM_B" <> suffix)
      let compaction_after = input_key(harness, inventory)
      assert compaction_before.key != compaction_after.key
      assert compaction_before.saved == compaction_after.saved

      // Clearing only the prompt value leaves the display identity selected,
      // but the legacy system file must still be part of discovery inputs.
      bind(harness, None, Some("File-backed Guide"))
      write_system(harness, "SYSTEM_C" <> suffix)
      let identity_before = input_key(harness, inventory)
      write_system(harness, "SYSTEM_D" <> suffix)
      let identity_after = input_key(harness, inventory)
      assert identity_before.key != identity_after.key
      assert identity_before.saved == identity_after.saved

      bind(
        harness,
        Some(prompts.PromptSet(Some("Explicit main instructions"), None, [])),
        Some("File-backed Guide"),
      )
      write_system(harness, "SYSTEM_E" <> suffix)
      let explicit_before = input_key(harness, inventory)
      write_system(harness, "SYSTEM_F" <> suffix)
      let explicit_after = input_key(harness, inventory)
      assert explicit_before.key == explicit_after.key
      assert explicit_before.saved == explicit_after.saved
    },
  )
  h.stop(harness)
}
