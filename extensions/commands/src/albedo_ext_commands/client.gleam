//// Resource bindings for the built-in human commands. The model command
//// implementations remain trusted calls through the session bridge.

import albedo_sdk/client_api as client
import gleam/http.{Get, Patch, Post, Put}
import gleam/json
import gleam/option.{None, Some}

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
) -> client.Field {
  let base = case choices {
    [] -> client.text_field(name, required)
    _ -> client.choice_field(name, required, choices)
  }
  client.Field(..base, label: label, description: description)
}

fn configuration_read(slash_name: String) -> client.Command {
  client.Command(
    slash_name,
    client.Read,
    [],
    client.Operation(
      ..client.operation_defaults(
        "getSessionConfiguration",
        Get,
        "/sessions/{session_id}/configuration",
        200,
      ),
      path: [#("session_id", client.Session("/id"))],
      result_schema: object_schema(["id", "model", "effort", "revision"]),
    ),
  )
}

fn configuration_edit(
  slash_name: String,
  fields: List(client.Field),
  body: List(#(String, client.Binding)),
) -> client.Command {
  client.Command(
    slash_name,
    client.Mutation,
    fields,
    client.Operation(
      "patchSession",
      Patch,
      "/sessions/{session_id}/configuration",
      [#("session_id", client.Session("/id"))],
      [],
      [#("If-Match", client.Session("/configuration_etag"))],
      body,
      object_schema(["resource", "application"]),
      Some(200),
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
        "patchFastMode",
        Patch,
        "/sessions/{session_id}/fast-mode",
        [#("session_id", client.Session("/id"))],
        [],
        [#("If-Match", client.Session("/configuration_etag"))],
        [#("/state", client.Literal(json.string("toggle")))],
        object_schema(["fast", "support", "message"]),
        Some(200),
      ),
    ),
    configuration_read("/live-output"),
    configuration_edit(
      "/live-output",
      [
        client.Field(
          ..client.text_field("live_output", True),
          kind: client.Choice,
          label: "Live output",
          choices: [
            #(json.string("stream"), "stream"),
            #(json.string("capped"), "capped"),
            #(json.string("off"), "off"),
            #(json.null(), "default"),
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
        ..client.operation_defaults(
          "getSessionTier",
          Get,
          "/sessions/{session_id}/tier",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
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
        ..client.operation_defaults(
          "generateSessionTitle",
          Post,
          "/sessions/{session_id}/title-generation",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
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
        client.Field(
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
        ..client.operation_defaults(
          "getContext",
          Get,
          "/sessions/{session_id}/context",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
        result_schema: object_schema(["state", "snapshot_id", "sections"]),
      ),
    ),
    client.Command(
      "/reload",
      client.Mutation,
      [
        client.Field(
          "target",
          "Reload",
          client.Choice,
          False,
          json.string("both"),
          [
            #(json.string("session"), "Session composition"),
            #(json.string("models"), "Model catalogs"),
            #(json.string("both"), "Both"),
            #(json.string("personas"), "Persona files"),
          ],
          "Apply saved session choices, refetch model catalogs, or import changed persona files.",
          None,
        ),
      ],
      client.Operation(
        ..client.operation_defaults(
          "reloadSession",
          Post,
          "/sessions/{session_id}/reload",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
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
        client.Field(
          ..client.text_field("action_id", False),
          kind: client.Hidden,
          description: "Client-owned UUIDv7 retained through receipt recovery.",
        ),
      ],
      client.Operation(
        ..client.operation_defaults(
          "putCompaction",
          Put,
          "/sessions/{session_id}/compactions/{action_id}",
          202,
        ),
        path: [
          #("session_id", client.Session("/id")),
          #("action_id", client.Form("/action_id")),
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
        ..client.operation_defaults(
          "getSessionMedia",
          Get,
          "/sessions/{session_id}/media",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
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
        ..client.operation_defaults(
          "shakeSessionMedia",
          Post,
          "/sessions/{session_id}/media/shake",
          200,
        ),
        path: [#("session_id", client.Session("/id"))],
        body: client.form_body(["media"]),
        result_schema: object_schema(["media", "clip_budget", "message"]),
      ),
    ),
    client.Command(
      "/raise-cap",
      client.Read,
      [],
      client.Operation(
        ..client.operation_defaults("getModels", Get, "/models", 200),
        query: [#("provider_profile", client.Session("/provider_profile"))],
        result_schema: object_schema(["items", "next"]),
      ),
    ),
  ]
}
