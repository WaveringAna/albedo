//// Protocol 3 configuration projections. Revisions and preferences come from
//// the durable session owner; these encoders perform no mutation or lookup.

import albedo/http/http_api
import albedo/platform/settings/live_output
import albedo/records/history/queued_switch
import albedo/records/storage/sessions/session_configuration
import albedo_bytes/scalars
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/prompts
import albedo_web/etag
import albedo_wire
import albedo_wire/common
import albedo_wire/sessions as wire
import albedo_wire_router as router
import gleam/bool
import gleam/dict
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

pub type Change {
  Edit(session_configuration.Patch)
  Move(workspace: String, family_revision: String)
}

/// What an ACP attachment token may authorize in a change.
pub type AttachmentScope {
  Execution
  /// Extension selection, which a token covers only for compaction strategies.
  Extensions(dict.Dict(String, Option(Bool)))
  Forbidden
}

pub fn attachment_scope(change: Change) -> AttachmentScope {
  case change {
    Move(..) -> Forbidden
    Edit(patch) -> patch_scope(patch)
  }
}

/// Only one of model, effort, context window, or extensions may move.
fn patch_scope(patch: session_configuration.Patch) -> AttachmentScope {
  let nothing_else = remaining(patch) == session_configuration.no_edits
  case patch {
    session_configuration.Patch(
      model: Some(_),
      effort: None,
      context_window: None,
      selection: session_configuration.SelectionPatch(None, None, None, None),
      ..,
    )
      if nothing_else
    -> Execution
    session_configuration.Patch(
      provider_profile: None,
      model: None,
      effort: Some(_),
      context_window: None,
      selection: session_configuration.SelectionPatch(None, None, None, None),
      ..,
    )
      if nothing_else
    -> Execution
    session_configuration.Patch(
      provider_profile: None,
      model: None,
      effort: None,
      context_window: Some(_),
      selection: session_configuration.SelectionPatch(None, None, None, None),
      ..,
    )
      if nothing_else
    -> Execution
    session_configuration.Patch(
      provider_profile: None,
      model: None,
      effort: None,
      context_window: None,
      selection: session_configuration.SelectionPatch(
        extensions: Some(Some(changes)),
        skills: None,
        instructions: None,
        mcp: None,
      ),
      ..,
    )
      if nothing_else
    -> Extensions(changes)
    _ -> Forbidden
  }
}

/// The patch with every field an attachment token can cover removed.
fn remaining(
  patch: session_configuration.Patch,
) -> session_configuration.Patch {
  session_configuration.Patch(
    ..patch,
    provider_profile: None,
    model: None,
    effort: None,
    context_window: None,
    selection: session_configuration.SelectionPatch(None, None, None, None),
  )
}

const empty_session_patch =
  wire.SessionPatch(
    name: albedo_wire.Keep,
    provider_profile: None,
    model: None,
    effort: albedo_wire.Keep,
    tier: albedo_wire.Keep,
    fast: None,
    cyber_access: albedo_wire.Keep,
    context_window: albedo_wire.Keep,
    live_output: albedo_wire.Keep,
    preferences: None,
    selection: None,
    prompts: albedo_wire.Keep,
    assistant_name: None,
    catalog_revision: None,
    workspace: None,
    family_revision: None,
  )

fn invalid_configuration() -> sdk_http_api.Failure {
  sdk_http_api.invalid(
    "configuration fields have invalid values or unknown fields",
  )
}

fn patch_option(value: albedo_wire.Patch(a)) -> Option(Option(a)) {
  case value {
    albedo_wire.Keep -> None
    albedo_wire.Clear -> Some(None)
    albedo_wire.Set(present) -> Some(Some(present))
  }
}

fn patch_option_map(
  value: albedo_wire.Patch(a),
  transform: fn(a) -> b,
) -> Option(Option(b)) {
  case value {
    albedo_wire.Keep -> None
    albedo_wire.Clear -> Some(None)
    albedo_wire.Set(present) -> Some(Some(transform(present)))
  }
}

pub fn change(
  req: request.Request(BitArray),
) -> Result(Change, sdk_http_api.Failure) {
  use patch <- result.try(sdk_http_api.schema_body(
    req,
    http_api.with_prompt_shorthand(wire.session_patch_decoder()),
  ))
  case patch.workspace, patch.family_revision {
    Some(workspace), Some(family_revision) -> {
      let only_move =
        wire.SessionPatch(..patch, workspace: None, family_revision: None)
        == empty_session_patch
      use <- bool.guard(!only_move, Error(invalid_configuration()))
      use _ <- result.try(
        http_api.require_nonblank([workspace, family_revision]),
      )
      Ok(Move(workspace, family_revision))
    }
    Some(_), None | None, Some(_) -> Error(invalid_configuration())
    None, None -> edit_patch(patch)
  }
}

fn edit_patch(
  patch: wire.SessionPatch,
) -> Result(Change, sdk_http_api.Failure) {
  let #(pinned, archived, pin_before) = case patch.preferences {
    None -> #(None, None, None)
    Some(preferences) -> #(
      preferences.pinned,
      preferences.archived,
      patch_option(preferences.pin_before),
    )
  }
  let selection = case patch.selection {
    None -> session_configuration.SelectionPatch(None, None, None, None)
    Some(selection) ->
      session_configuration.SelectionPatch(
        extensions: patch_option(selection.extensions),
        skills: patch_option(selection.skills),
        instructions: patch_option(selection.instructions),
        mcp: patch_option(selection.mcp),
      )
  }
  use _ <- result.try(
    http_api.require_nonblank(
      option.values([
        patch.provider_profile,
        patch.model,
        patch.catalog_revision,
        option.flatten(pin_before),
      ]),
    ),
  )
  use _ <- result.try(validate_selection_keys(selection))
  use prompt_values <- result.try(case patch.prompts {
    albedo_wire.Keep -> Ok(None)
    albedo_wire.Clear -> Ok(Some(None))
    albedo_wire.Set(value) ->
      http_api.prompt_set(Some(value)) |> result.map(Some)
  })
  Ok(
    Edit(session_configuration.Patch(
      name: patch_option(patch.name),
      provider_profile: patch.provider_profile,
      model: patch.model,
      effort: patch_option(patch.effort),
      tier: patch_option(patch.tier),
      fast: patch.fast,
      cyber_access: patch_option_map(
        patch.cyber_access,
        wire.session_patch_cyber_access_to_string,
      ),
      context_window: patch_option(patch.context_window),
      pinned:,
      archived:,
      pin_before:,
      selection:,
      catalog_revision: patch.catalog_revision,
      prompts: prompt_values,
      assistant_name: patch.assistant_name,
      live_output: patch_option_map(patch.live_output, from_wire_mode),
    )),
  )
}

fn validate_selection_keys(
  selection: session_configuration.SelectionPatch,
) -> Result(Nil, sdk_http_api.Failure) {
  let keys =
    option.values([
      option.flatten(selection.extensions),
      option.flatten(selection.skills),
      option.flatten(selection.instructions),
      option.flatten(selection.mcp),
    ])
    |> list.flat_map(dict.keys)
  use _ <- result.try(http_api.require_nonblank(keys))
  case list.all(keys, fn(key) { scalars.length(key) <= 512 }) {
    True -> Ok(Nil)
    False -> Error(invalid_configuration())
  }
}

fn from_wire_mode(value: common.LiveOutput) -> live_output.Mode {
  case value {
    common.LiveOutputStream -> live_output.Stream
    common.LiveOutputCapped -> live_output.Capped
    common.LiveOutputOff -> live_output.Off
  }
}

fn revision(value: session_configuration.Configuration) -> String {
  "config-" <> value.id <> "-" <> int.to_string(value.revision)
}

pub fn family_revision(value: session_configuration.Configuration) -> String {
  "family-"
  <> value.family.root_id
  <> "-"
  <> int.to_string(value.family.revision)
}

pub fn encode(value: session_configuration.Configuration) -> json.Json {
  wire.encode_session_configuration(configuration(value))
}

fn configuration(
  value: session_configuration.Configuration,
) -> wire.SessionConfiguration {
  let selected = fn(values) {
    dict.map_values(values, fn(_, enabled) { Some(enabled) })
  }
  wire.SessionConfiguration(
    prompts: Some(option.map(value.prompts, prompt_metadata)),
    assistant_name: Some(value.assistant_name),
    id: value.id,
    // Only the explicit name. The automatic title follows every prompt, and
    // folding it in would turn each prompt into a configuration conflict.
    name: value.name,
    workspace: value.workspace,
    provider_profile: nonempty(value.provider_profile),
    model: nonempty(value.model),
    effort: value.effort,
    tier: Some(value.tier),
    fast: value.fast,
    cyber_access: Some(
      option.then(value.cyber_access, fn(access) {
        wire.session_configuration_cyber_access_from_string(access)
        |> option.from_result
      }),
    ),
    context_window: Some(value.context_window),
    live_output: Some(option.map(value.live_output, mode)),
    preferences: wire.SessionConfigurationPreferences(
      pinned: value.preferences.pinned,
      pin_order: value.preferences.pin_order,
      archived: value.preferences.archived,
    ),
    selection: wire.SelectionOverrides(
      extensions: selected(value.selection.extensions),
      skills: selected(value.selection.skills),
      instructions: selected(value.selection.instructions),
      mcp: selected(value.selection.mcp),
    ),
    revision: revision(value),
  )
}

fn nonempty(value: String) -> Option(String) {
  case value {
    "" -> None
    _ -> Some(value)
  }
}

fn mode(value: live_output.Mode) -> common.LiveOutput {
  case value {
    live_output.Stream -> common.LiveOutputStream
    live_output.Capped -> common.LiveOutputCapped
    live_output.Off -> common.LiveOutputOff
  }
}

pub fn prompt_metadata(metadata: prompts.Metadata) -> wire.PromptMetadata {
  wire.PromptMetadata(
    has_system: metadata.has_system,
    has_compaction: metadata.has_compaction,
    sources: list.map(metadata.sources, fn(source) {
      common.PromptSource(
        name: source.name,
        path: source.path,
        workspace: Some(source.workspace),
        id: Some(source.id),
        revision: Some(source.revision),
      )
    }),
  )
}

/// Family membership is not configuration, so it stays out of this
/// representation and its validator: a child spawning, closing, or being
/// deleted bumps the family revision without making a client's observed
/// configuration stale, exactly as the automatic title may not. Family reads
/// and family changes use the session representation's own revision.
pub fn etag(value: session_configuration.Configuration) -> String {
  etag.strong(encode(value) |> json.to_string)
}

pub fn resource(
  value: session_configuration.Configuration,
) -> wire.SessionConfigurationResource {
  let record = configuration(value)
  wire.SessionConfigurationResource(
    url: router.path(router.GetSessionConfiguration(value.id)),
    etag: etag.strong(
      wire.encode_session_configuration(record) |> json.to_string,
    ),
    value: record,
  )
}

/// What the session changes to at its next request and who asked for each field.
pub fn pending(
  queued: Option(queued_switch.PendingSwitch),
  session: String,
) -> Option(wire.PendingSwitch) {
  use queued <- option.map(queued)
  let by = fn(asker) {
    case asker {
      queued_switch.Person -> wire.PendingSwitchAskerUser
      queued_switch.Agent(id) if id == session -> wire.PendingSwitchAskerModel
      queued_switch.Agent(_) -> wire.PendingSwitchAskerParent
    }
  }
  let choice = fn(asked: queued_switch.Asked(Option(String))) {
    wire.PendingChoice(by: by(asked.by), value: asked.value)
  }
  wire.PendingSwitch(
    model: option.map(queued.model, fn(model) {
      wire.PendingSwitchModel(
        by: by(model.by),
        provider_profile: model.value.0,
        model: model.value.1,
      )
    }),
    effort: option.map(queued.effort, choice),
    tier: option.map(queued.tier, choice),
  )
}

pub fn preferences(
  value: session_configuration.Preferences,
) -> wire.SessionPreferences {
  wire.SessionPreferences(
    pinned: value.pinned,
    pin_order: value.pin_order,
    archived: value.archived,
    opens: value.opens,
  )
}
