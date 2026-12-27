//// A session's model and effort commands, against a provider catalog.
////
//// Defects: a command that changes the saved provider defaults instead of
//// only the session, or keeps a prepared request built for the old model; a
//// refused model or effort that still changes the configuration; an effort
//// the new model does not list accepted, including the profile's inherited
//// one, or a new session refused for that inherited level; a busy session accepting a model command, even an unchanged one;
//// saved intent (`default`, or a legacy null) that a restart
//// or model switch turns into a different request effort. The commands go
//// through `command_state`, as the kernel's `commands` binding calls them,
//// on the in-process harness; the effort each request asks for is read off
//// the scripted provider. The resolution rules themselves are a property in
//// runtime/effort_test.

import albedo/observation/context_snapshot
import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/runtime/services/command_state
import albedo/session
import albedo/session/registry/registry_creation
import albedo/support/turn_harness as h
import albedo_file
import albedo_model as types
import albedo_property
import albedo_sdk/command
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn catalog() -> h.Catalog {
  h.Catalog(
    [
      #("first", [types.Low, types.High]),
      #("second", [types.Medium, types.High]),
      #("third", [types.Low, types.Medium]),
    ],
    Some("high"),
  )
}

fn state(harness: h.Harness, op: command.StateOp) -> Result(String, String) {
  case command_state.context(harness.id).state(op) {
    Ok(value) -> Ok(json.to_string(command.result_json(value)))
    Error(error) -> Error(command.state_error_text(error))
  }
}

fn select(
  harness: h.Harness,
  model: String,
  effort: Option(String),
) -> Result(String, String) {
  state(harness, command.ModelSelect(model, None, effort))
}

fn configuration(harness: h.Harness) -> config.Configuration {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  captured.configuration
}

fn defaults(harness: h.Harness) -> BitArray {
  let assert Ok(bytes) = albedo_file.read(harness.home <> "/config.json")
  bytes
}

fn prepared(harness: h.Harness) -> Bool {
  let assert Ok(snapshot) = session.prepared_context(harness.session, None)
  context_snapshot.identity(snapshot) != None
}

/// Run a turn and return the effort its request asked for.
fn turn_effort(harness: h.Harness) -> Option(types.Effort) {
  h.push(harness, [h.text("done")])
  let _ = h.say(harness, "prepare a request")
  h.idle(harness, 30_000)
  let assert Ok(last) = list.last(h.efforts(harness))
  last
}

fn patch(harness: h.Harness, effort: Option(Option(String))) -> Nil {
  let current = configuration(harness)
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: None,
        effort:,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  Nil
}

pub fn a_new_session_starts_on_a_model_without_the_profiles_level_test() -> Nil {
  let harness = h.start_with_catalog([], [], catalog())
  let starting = fn(model, supplied) {
    registry_creation.selected_effort(
      harness.host,
      harness.home,
      configuration(harness).provider_profile,
      model,
      supplied,
    )
  }
  assert starting("first", None) == Ok(Some("inherit"))
  assert starting("third", None) == Ok(Some("default"))
  assert starting("third", Some("inherit"))
    == Error(refusal.SavedEffortUnsupported)
}

pub fn a_tier_is_validated_by_the_extension_and_cleared_on_a_model_switch_test() -> Nil {
  let harness = h.start_with_catalog([], [], catalog())
  let assert Ok(_) =
    state(harness, command.TierSelect(Some("fast"), command.UserCall))
  assert configuration(harness).tier == Some("fast")
  let assert Error(refused) =
    state(harness, command.TierSelect(Some("nope"), command.UserCall))
  assert string.contains(refused, "does not offer the tier nope")
  assert configuration(harness).tier == Some("fast")
  let assert Ok(read) = state(harness, command.TierGet)
  assert string.contains(read, "\"tier\":\"fast\"")
  assert string.contains(read, "\"status\":\"supported\"")
  let assert Ok(_) = select(harness, "second", None)
  assert configuration(harness).tier == None
  let assert Ok(_) =
    state(harness, command.TierSelect(Some("fast"), command.UserCall))
  let assert Ok(_) =
    state(harness, command.TierSelect(Some("default"), command.UserCall))
  assert configuration(harness).tier == None
}

pub fn commands_change_only_the_session_and_its_prepared_request_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([], [], catalog())
  let saved = defaults(harness)
  assert turn_effort(harness) == Some(types.High)
  assert prepared(harness)
  let assert Ok(selected) = select(harness, "second", None)
  assert string.contains(selected, "\"model\":\"second\"")
  assert string.contains(selected, "\"effort\":\"inherit\"")
  assert !prepared(harness)
  assert defaults(harness) == saved
  let _ = turn_effort(harness)

  assert state(harness, command.EffortSelect(" LOW ", command.UserCall))
    == Error("unsupported reasoning effort: low; available: medium, high")
  assert prepared(harness)
  let assert Ok(changed) =
    state(harness, command.EffortSelect(" MEDIUM ", command.UserCall))
  assert string.contains(changed, "\"effort\":\"medium\"")
  assert defaults(harness) == saved

  // A refusal leaves the configuration as it was.
  let before = configuration(harness)
  let assert Error(rejected) = select(harness, "third", Some("high"))
  assert string.contains(rejected, "unsupported reasoning effort")
  assert configuration(harness) == before
  let assert Ok(_) =
    state(harness, command.EffortSelect("high", command.UserCall))
  let before = configuration(harness)
  let assert Error(rejected) = select(harness, "third", None)
  assert string.contains(rejected, "unsupported reasoning effort")
  assert configuration(harness) == before
  let assert Ok(_) = select(harness, "third", Some("default"))
  assert configuration(harness).effort == Some("default")
  assert configuration(harness).model == "third"
  assert defaults(harness) == saved
  h.stop(harness)
}

/// `default` asks for the model's own default: no effort on the wire, past
/// the profile's override, across a model switch and a restart. An explicit
/// level is sent as is, and `inherit` returns to the profile's.
pub fn saved_intent_survives_a_switch_and_a_restart_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([], [], catalog())
  assert turn_effort(harness) == Some(types.High)
  patch(harness, Some(Some("default")))
  assert turn_effort(harness) == None
  patch(harness, Some(Some("low")))
  assert turn_effort(harness) == Some(types.Low)
  patch(harness, Some(Some("inherit")))
  assert turn_effort(harness) == Some(types.High)
  patch(harness, Some(Some("default")))
  let assert Ok(_) = select(harness, "third", None)
  assert configuration(harness).effort == Some("default")
  assert turn_effort(harness) == None
  let harness = h.restart(harness)
  assert configuration(harness).effort == Some("default")
  assert turn_effort(harness) == None
  h.stop(harness)
}

/// A legacy null effort keeps omitting the effort after a restart.
pub fn a_legacy_null_effort_keeps_omission_after_a_restart_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start_with_catalog([], [], catalog())
  patch(harness, Some(None))
  assert turn_effort(harness) == None
  let harness = h.restart(harness)
  assert configuration(harness).effort == None
  assert turn_effort(harness) == None
  h.stop(harness)
}

/// While a turn runs, a model command is refused even when it changes
/// nothing, and the configuration and defaults stay as they were.
pub fn a_model_command_is_refused_even_unchanged_during_a_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog(
      [h.Reply([], h.Waits(reached, h.text_turn("done")))],
      [],
      catalog(),
    )
  let _ = h.say(harness, "hold the turn")
  let assert Ok(release) = process.receive(reached, 20_000)
  let before = configuration(harness)
  let saved = defaults(harness)
  assert select(harness, "first", None)
    == Error("model must be nonempty and session idle")
  assert configuration(harness) == before
  assert defaults(harness) == saved
  process.send(release, Nil)
  h.idle(harness, 30_000)
  h.stop(harness)
}

/// The context window is no model change, so the model can set it from inside
/// the turn that runs its cell; an invalid window still leaves it alone.
pub fn the_context_window_changes_during_a_turn_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let reached = process.new_subject()
  let harness =
    h.start_with_catalog(
      [h.Reply([], h.Waits(reached, h.text_turn("done")))],
      [],
      catalog(),
    )
  let _ = h.say(harness, "hold the turn")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(set) = state(harness, command.CompactAtSet(Some(80_000)))
  assert string.contains(set, "\"context_window\":80000")
  assert configuration(harness).context_window == Some(80_000)
  assert state(harness, command.CompactAtSet(Some(0)))
    == Error("context window must be a positive token count")
  assert configuration(harness).context_window == Some(80_000)
  let assert Ok(_) = state(harness, command.CompactAtSet(None))
  assert configuration(harness).context_window == None
  process.send(release, Nil)
  h.idle(harness, 30_000)
  h.stop(harness)
}
