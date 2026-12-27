//// Protocol 3 configuration projections. Revisions and preferences come from
//// the durable session owner; these encoders perform no mutation or lookup.

import albedo/http/http_api
import albedo/platform/settings/live_output
import albedo/records/history/queued_switch
import albedo/records/storage/sessions/session_configuration
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/prompts
import albedo_web/etag
import gleam/dict
import gleam/dynamic/decode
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

/// Keep absent and explicit null distinct: merge patch uses null to clear an
/// override, while an omitted field preserves its current value.
fn optional_edit(
  key: String,
  decoder: decode.Decoder(a),
) -> decode.Decoder(Option(a)) {
  decode.optional_field(key, None, decode.map(decoder, Some), decode.success)
}

fn selection_patch() -> decode.Decoder(session_configuration.SelectionPatch) {
  let choices =
    decode.optional(decode.dict(
      sdk_http_api.bounded_string(512, True),
      decode.optional(decode.bool),
    ))
  sdk_http_api.object(["extensions", "skills", "instructions", "mcp"], {
    use extensions <- decode.then(optional_edit("extensions", choices))
    use skills <- decode.then(optional_edit("skills", choices))
    use instructions <- decode.then(optional_edit("instructions", choices))
    use mcp <- decode.then(optional_edit("mcp", choices))
    decode.success(session_configuration.SelectionPatch(
      extensions,
      skills,
      instructions,
      mcp,
    ))
  })
}

pub fn change(
  req: request.Request(BitArray),
) -> Result(Change, sdk_http_api.Failure) {
  use raw <- result.try(sdk_http_api.body(
    req,
    [
      "name",
      "provider_profile",
      "model",
      "effort",
      "tier",
      "fast",
      "cyber_access",
      "context_window",
      "preferences",
      "selection",
      "catalog_revision",
      "workspace",
      "family_revision",
      "prompts",
      "assistant_name",
      "live_output",
    ],
    decode.dynamic,
  ))
  let moving =
    decode.run(raw, decode.dict(decode.string, decode.dynamic))
    |> result.map(fn(fields) {
      dict.has_key(fields, "workspace")
      || dict.has_key(fields, "family_revision")
    })
    |> result.unwrap(False)
  let decoder = case moving {
    True ->
      sdk_http_api.object(["workspace", "family_revision"], {
        use workspace <- decode.field(
          "workspace",
          sdk_http_api.bounded_string(4096, True),
        )
        use family_revision <- decode.field(
          "family_revision",
          sdk_http_api.bounded_string(512, True),
        )
        decode.success(Move(workspace, family_revision))
      })
    False ->
      sdk_http_api.object(
        [
          "name",
          "provider_profile",
          "model",
          "effort",
          "tier",
          "fast",
          "cyber_access",
          "context_window",
          "preferences",
          "selection",
          "catalog_revision",
          "prompts",
          "assistant_name",
          "live_output",
        ],
        {
          use name <- decode.then(optional_edit(
            "name",
            decode.optional(sdk_http_api.bounded_string(4096, False)),
          ))
          use provider <- decode.then(optional_edit(
            "provider_profile",
            sdk_http_api.bounded_string(512, True),
          ))
          use model <- decode.then(optional_edit(
            "model",
            sdk_http_api.bounded_string(512, True),
          ))
          use effort <- decode.then(optional_edit(
            "effort",
            decode.optional(sdk_http_api.bounded_string(100, False)),
          ))
          use tier <- decode.then(optional_edit(
            "tier",
            decode.optional(sdk_http_api.bounded_string(100, False)),
          ))
          use fast <- decode.then(optional_edit("fast", decode.bool))
          use cyber_access <- decode.then(optional_edit(
            "cyber_access",
            decode.optional(
              decode.string
              |> decode.then(fn(value) {
                case value {
                  "daybreak_blue" -> decode.success(value)
                  _ ->
                    decode.failure(
                      value,
                      "cyber_access must be daybreak_blue or null",
                    )
                }
              }),
            ),
          ))
          use context_window <- decode.then(optional_edit(
            "context_window",
            decode.optional(http_api.context_window()),
          ))
          use preferences <- decode.optional_field(
            "preferences",
            #(None, None, None),
            sdk_http_api.object(["pinned", "archived", "pin_before"], {
              use pinned <- decode.then(optional_edit("pinned", decode.bool))
              use archived <- decode.then(optional_edit("archived", decode.bool))
              use pin_before <- decode.then(optional_edit(
                "pin_before",
                decode.optional(sdk_http_api.bounded_string(512, True)),
              ))
              decode.success(#(pinned, archived, pin_before))
            }),
          )
          use selection <- decode.optional_field(
            "selection",
            session_configuration.SelectionPatch(None, None, None, None),
            selection_patch(),
          )
          use catalog_revision <- decode.then(optional_edit(
            "catalog_revision",
            sdk_http_api.bounded_string(512, True),
          ))
          use prompt_values <- decode.then(optional_edit(
            "prompts",
            decode.optional(prompts.decoder()),
          ))
          use assistant_name <- decode.then(optional_edit(
            "assistant_name",
            decode.optional(sdk_http_api.bounded_string(128, False)),
          ))
          use chosen_output <- decode.then(optional_edit(
            "live_output",
            decode.optional(live_output.decoder()),
          ))
          decode.success(
            Edit(session_configuration.Patch(
              name,
              provider,
              model,
              effort,
              tier,
              fast,
              cyber_access,
              context_window,
              preferences.0,
              preferences.1,
              preferences.2,
              selection,
              catalog_revision,
              prompt_values,
              assistant_name,
              chosen_output,
            )),
          )
        },
      )
  }
  decode.run(raw, decoder)
  |> result.replace_error(sdk_http_api.invalid(
    "configuration fields have invalid values or unknown fields",
  ))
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
  json.object([
    #("prompts", json.nullable(value.prompts, prompts.encode_metadata)),
    #("assistant_name", json.nullable(value.assistant_name, json.string)),
    #("id", json.string(value.id)),
    // Only the explicit name: the automatic title follows every prompt, and
    // folding it in would turn each prompt into a configuration conflict.
    #("name", json.nullable(value.name, json.string)),
    #("workspace", json.string(value.workspace)),
    #("provider_profile", case value.provider_profile {
      "" -> json.null()
      profile -> json.string(profile)
    }),
    #("model", case value.model {
      "" -> json.null()
      model -> json.string(model)
    }),
    #("effort", json.nullable(value.effort, json.string)),
    #("tier", json.nullable(value.tier, json.string)),
    #("fast", json.bool(value.fast)),
    #("cyber_access", json.nullable(value.cyber_access, json.string)),
    #("context_window", json.nullable(value.context_window, json.int)),
    #(
      "live_output",
      json.nullable(
        option.map(value.live_output, live_output.name),
        json.string,
      ),
    ),
    #("preferences", preferences(value.preferences, False)),
    #("selection", selection(value.selection)),
    #("revision", json.string(revision(value))),
  ])
}

/// Family membership is not configuration, so it stays out of this
/// representation and its validator: a child spawning, closing, or being
/// deleted bumps the family revision without making a client's observed
/// configuration stale, exactly as the automatic title may not. Family reads
/// and family changes use the session representation's own revision.
pub fn etag(value: session_configuration.Configuration) -> String {
  etag.strong(encode(value) |> json.to_string)
}

pub fn resource(value: session_configuration.Configuration) -> json.Json {
  sdk_http_api.resource(
    "/sessions/" <> value.id <> "/configuration",
    etag(value),
    encode(value),
  )
}

/// What the session changes to at its next request, each field with who
/// asked for it; null when nothing is queued.
pub fn pending(
  queued: Option(queued_switch.PendingSwitch),
  session: String,
) -> json.Json {
  use queued <- json.nullable(queued)
  let asked = fn(asked: Option(queued_switch.Asked(value)), fields) {
    use asked <- json.nullable(asked)
    json.object([
      #(
        "by",
        json.string(case asked.by {
          queued_switch.Person -> "user"
          queued_switch.Agent(id) if id == session -> "model"
          queued_switch.Agent(_) -> "parent"
        }),
      ),
      ..fields(asked.value)
    ])
  }
  let choice = fn(value) { [#("value", json.nullable(value, json.string))] }
  json.object([
    #(
      "model",
      asked(queued.model, fn(model) {
        [
          #("provider_profile", json.string(model.0)),
          #("model", json.string(model.1)),
        ]
      }),
    ),
    #("effort", asked(queued.effort, choice)),
    #("tier", asked(queued.tier, choice)),
  ])
}

pub fn preferences(
  value: session_configuration.Preferences,
  include_opens: Bool,
) -> json.Json {
  let fields = [
    #("pinned", json.bool(value.pinned)),
    #("pin_order", json.nullable(value.pin_order, json.int)),
    #("archived", json.bool(value.archived)),
  ]
  json.object(case include_opens {
    True -> [#("opens", json.int(value.opens)), ..fields]
    False -> fields
  })
}

fn selection(value: session_configuration.Selection) -> json.Json {
  let choices = fn(values) {
    json.object(
      dict.to_list(values)
      |> list.map(fn(choice) { #(choice.0, json.bool(choice.1)) }),
    )
  }
  json.object([
    #("extensions", choices(value.extensions)),
    #("skills", choices(value.skills)),
    #("instructions", choices(value.instructions)),
    #("mcp", choices(value.mcp)),
  ])
}
