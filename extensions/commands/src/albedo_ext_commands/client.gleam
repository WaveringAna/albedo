//// Resource bindings for the built-in human commands. The model command
//// implementations remain trusted calls through the session bridge.

import albedo_sdk/client_api as client
import albedo_wire/common
import albedo_wire_operations as ops
import gleam/json
import gleam/option.{Some}

fn object_schema(required: List(String)) -> json.Json {
  json.object([
    #("type", json.string("object")),
    #("required", json.array(required, json.string)),
  ])
}

fn field(
  name: String,
  label: String,
  required: Bool,
  choices: List(String),
  description: String,
) -> common.FormField {
  let base = case choices {
    [] -> client.text_field(name, required)
    _ -> client.choice_field(name, required, choices)
  }
  common.FormField(..base, label: label, description: description)
}

fn configuration_read(slash_name: String) -> client.Command {
  client.Command(
    slash_name,
    client.Read,
    [],
    client.Operation(
      ..client.operation(ops.op_get_session_configuration),
      path: [#("session_id", common.BindingSession("/id"))],
      result_schema: object_schema(["id", "model", "effort", "revision"]),
    ),
  )
}

fn configuration_edit(
  slash_name: String,
  fields: List(common.FormField),
  body: List(#(String, common.Binding)),
) -> client.Command {
  client.Command(
    slash_name,
    client.Mutation,
    fields,
    client.Operation(
      ..client.operation(ops.op_patch_session),
      path: [#("session_id", common.BindingSession("/id"))],
      headers: [#("If-Match", common.BindingSession("/configuration_etag"))],
      body:,
      result_schema: object_schema(["resource", "application"]),
    ),
  )
}

pub fn commands() -> List(client.Command) {
  [
    configuration_read("/model"),
    configuration_edit(
      "/model",
      [
        field(
          "model",
          "Model",
          True,
          [],
          "Select the model for this session and new ones.",
        ),
        field(
          "provider_profile",
          "Provider profile",
          False,
          [],
          "Select a saved profile when changing providers.",
        ),
        field(
          "effort",
          "Reasoning effort",
          False,
          [],
          "Choose a level supported by this model.",
        ),
      ],
      client.form_body(["model", "provider_profile", "effort"]),
    ),
    client.Command(
      "/fast",
      client.Mutation,
      [],
      client.Operation(
        ..client.operation(ops.op_patch_fast_mode),
        path: [#("session_id", common.BindingSession("/id"))],
        headers: [#("If-Match", common.BindingSession("/configuration_etag"))],
        body: [#("/state", common.BindingLiteral(json.string("toggle")))],
        result_schema: object_schema(["fast", "support", "message"]),
      ),
    ),
    configuration_read("/live-output"),
    configuration_edit(
      "/live-output",
      [
        common.FormField(
          ..client.text_field("live_output", True),
          type_: common.FormFieldTypeChoice,
          label: "Live output",
          choices: [
            common.FormFieldChoicesItem(json.string("stream"), "stream"),
            common.FormFieldChoicesItem(json.string("capped"), "capped"),
            common.FormFieldChoicesItem(json.string("off"), "off"),
            common.FormFieldChoicesItem(json.null(), "default"),
          ],
          description: "How this session's replies stream: every frame, a slow preview past 200 tokens a second, or not until they commit. default follows the settings.",
        ),
      ],
      client.form_body(["live_output"]),
    ),
    configuration_read("/effort"),
    configuration_edit(
      "/effort",
      [
        field(
          "effort",
          "Reasoning effort",
          True,
          [],
          "Choose a level supported by this model.",
        ),
      ],
      client.form_body(["effort"]),
    ),
    client.Command(
      "/tier",
      client.Read,
      [],
      client.Operation(
        ..client.operation(ops.op_get_session_tier),
        path: [#("session_id", common.BindingSession("/id"))],
        result_schema: object_schema(["tier", "support", "message"]),
      ),
    ),
    configuration_edit(
      "/tier",
      [
        field(
          "tier",
          "Tier",
          True,
          [],
          "Choose a tier offered by this model's provider, or default.",
        ),
      ],
      client.form_body(["tier"]),
    ),
    client.Command(
      "/retitle",
      client.Mutation,
      [],
      client.Operation(
        ..client.operation(ops.op_generate_session_title),
        path: [#("session_id", common.BindingSession("/id"))],
        result_schema: object_schema(["message"]),
      ),
    ),
    configuration_read("/rename"),
    configuration_edit(
      "/rename",
      [field("name", "Name", True, [], "What to call this session.")],
      client.form_body(["name"]),
    ),
    configuration_read("/compact-at"),
    configuration_edit(
      "/compact-at",
      [
        common.FormField(
          ..client.integer_field("context_window", False),
          label: "Context window",
          description: "Tokens this session compacts against; omit to restore the model's window.",
        ),
      ],
      client.form_body(["context_window"]),
    ),
    client.Command(
      "/context",
      client.Read,
      [],
      client.Operation(
        ..client.operation(ops.op_get_context),
        path: [#("session_id", common.BindingSession("/id"))],
        result_schema: object_schema(["state", "snapshot_id", "sections"]),
      ),
    ),
    client.Command(
      "/reload",
      client.Mutation,
      [
        common.FormField(
          ..client.choice_field("target", False, []),
          label: "Reload",
          default: json.string("both"),
          choices: [
            common.FormFieldChoicesItem(
              json.string("session"),
              "Session composition",
            ),
            common.FormFieldChoicesItem(json.string("models"), "Model catalogs"),
            common.FormFieldChoicesItem(json.string("both"), "Both"),
            common.FormFieldChoicesItem(
              json.string("personas"),
              "Persona files",
            ),
          ],
          description: "Apply saved session choices, refetch model catalogs, or import changed persona files.",
        ),
      ],
      client.Operation(
        ..client.operation(ops.op_reload_session),
        path: [#("session_id", common.BindingSession("/id"))],
        body: client.form_body(["target"]),
        result_schema: json.object([
          #(
            "oneOf",
            json.preprocessed_array([
              object_schema(["session", "models"]),
              object_schema(["imported", "unchanged", "conflicts", "errors"]),
            ]),
          ),
        ]),
      ),
    ),
    client.Command(
      "/compact",
      client.Mutation,
      [
        field(
          "strategy",
          "Compaction strategy",
          False,
          [],
          "Omit to use the selected strategy.",
        ),
        common.FormField(
          ..client.text_field("action_id", False),
          type_: common.FormFieldTypeHidden,
          description: "Client-owned UUIDv7 retained through receipt recovery.",
        ),
      ],
      client.Operation(
        ..client.operation(ops.op_put_compaction),
        // New submissions return 202. A replay can return a completed receipt.
        success_status: Some(202),
        path: [
          #("session_id", common.BindingSession("/id")),
          #("action_id", common.BindingForm("/action_id")),
        ],
        body: client.form_body(["strategy"]),
        result_schema: object_schema(["id", "session_id", "state", "result"]),
      ),
    ),
    client.Command(
      "/shake",
      client.Read,
      [],
      client.Operation(
        ..client.operation(ops.op_get_session_media),
        path: [#("session_id", common.BindingSession("/id"))],
        result_schema: object_schema(["media", "clip_budget", "message"]),
      ),
    ),
    client.Command(
      "/shake",
      client.Mutation,
      [
        field(
          "media",
          "Media",
          True,
          [],
          "audio, video, image, all, or ids from the listing.",
        ),
      ],
      client.Operation(
        ..client.operation(ops.op_shake_session_media),
        path: [#("session_id", common.BindingSession("/id"))],
        body: client.form_body(["media"]),
        result_schema: object_schema(["media", "clip_budget", "message"]),
      ),
    ),
    client.Command(
      "/raise-cap",
      client.Read,
      [],
      client.Operation(
        ..client.operation(ops.op_list_models),
        // Keep the command's published catalog ID.
        id: "getModels",
        query: [
          #("provider_profile", common.BindingSession("/provider_profile")),
        ],
        result_schema: object_schema(["items", "next"]),
      ),
    ),
  ]
}
