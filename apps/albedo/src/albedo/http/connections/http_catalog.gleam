//// Protocol 3 catalog encoding from native discovery facts.

import albedo/assembly/composition/capability_catalog
import albedo/assembly/composition/shelves
import albedo/http/http_api
import albedo/kernel/commands/base
import albedo/observation/events
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo_bytes/scalars
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/skills/catalog as skills
import albedo_wire/common
import albedo_wire/sessions as wire
import albedo_wire/settings
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Global extension switches, independent of any session or loaded kernel.
pub fn global_extensions(
  host: runtime.Runtime,
  enabled: List(extension.Extension),
) -> List(settings.GlobalExtension) {
  let active = dict.from_list(list.map(enabled, fn(item) { #(item.name, Nil) }))
  let installed =
    list.map(runtime.installed(host), fn(item) {
      settings.GlobalExtension(
        id: item.name,
        title: Some(shelves.title(item)),
        description: item.description,
        requires: item.requires,
        enabled: dict.has_key(active, item.name),
        quarantined: False,
        diagnostic: None,
      )
    })
  let quarantined =
    list.map(runtime.quarantined(host), fn(item) {
      settings.GlobalExtension(
        id: item.name,
        title: Some(scalars.take(item.name, 256)),
        description: item.description,
        requires: [],
        enabled: False,
        quarantined: True,
        diagnostic: Some(item.reason),
      )
    })
  list.append(installed, quarantined)
}

pub fn candidate(
  candidate: session_catalog.Candidate,
) -> wire.CatalogCandidate {
  wire.CatalogCandidate(
    id: candidate.id,
    kind: case candidate.kind {
      capability_catalog.Extension -> wire.CatalogCandidateKindExtension
      capability_catalog.Skill -> wire.CatalogCandidateKindSkill
      capability_catalog.Instruction -> wire.CatalogCandidateKindInstruction
      capability_catalog.Mcp -> wire.CatalogCandidateKindMcp
    },
    title: candidate.title,
    description: candidate.description,
    source: candidate.source,
    resolved_source: candidate.resolved_source,
    preference_key: candidate.preference_key,
    valid: candidate.valid,
    eligible: candidate.eligible,
    effective_enabled: candidate.effective_enabled,
    global_preference: candidate.global_preference,
    session_override: candidate.session_override,
    shadowed_by: candidate.shadowed_by,
    dependencies: candidate.dependencies,
    quarantined: option.then(candidate.metadata, fn(metadata) {
      metadata.quarantined
    })
      != None,
    diagnostic: option.map(candidate.diagnostic, events.reason(
      "candidate_unavailable",
      _,
    )),
    extension: option.map(candidate.metadata, fn(summary) {
      wire.ExtensionMetadata(
        shelf: wire.extension_metadata_shelf_from_string(shelves.shelf(
          candidate.id,
          summary.plugins,
        ))
          |> result.unwrap(wire.ExtensionMetadataShelfReach),
        summary: shelves.summary(candidate.id),
        context: summary.context,
        tools: summary.tools,
        python_modules: summary.python_modules,
        plugins: summary.plugins,
      )
    }),
  )
}

fn argument(argument: command.Argument) -> common.FormField {
  common.FormField(
    name: argument.name,
    label: argument.name,
    type_: case argument.choices {
      [] -> common.FormFieldTypeText
      _ -> common.FormFieldTypeChoice
    },
    required: argument.required,
    default: json.null(),
    default_binding: None,
    choices: list.map(argument.choices, fn(value) {
      common.FormFieldChoicesItem(json.string(value), value)
    }),
    minimum: None,
    maximum: None,
    description: argument.description,
  )
}

/// Keep extension-owned JSON opaque until the command falls on this page.
pub opaque type Descriptor {
  Client(String, client_api.Command, String, Bool)
  Input(wire.InputCommand)
}

pub fn commands(observed: runtime.CatalogObservation) -> List(Descriptor) {
  let declared =
    observed.client_commands
    |> list.map(fn(entry) {
      Client(entry.0, entry.1, entry.2.description, entry.2.model_callable)
    })
  let inputs =
    observed.commands
    |> list.filter(fn(entry) { entry.1.user_turn })
    |> list.map(fn(entry) {
      input_command(
        entry.0,
        entry.1.name,
        entry.1.description,
        entry.1.arguments,
        entry.1.model_callable,
        skill_name: skill_name(entry.1),
      )
    })
  list.append(declared, inputs)
}

fn input_command(
  owner: String,
  name: String,
  description: String,
  arguments: List(command.Argument),
  model_callable: Bool,
  skill_name skill_name: Option(String),
) -> Descriptor {
  Input(wire.InputCommand(
    id: owner <> ":" <> name,
    slash_name: name,
    description:,
    arguments: list.map(arguments, argument),
    caller_permissions: case model_callable {
      True -> [
        wire.InputCommandCallerPermissionsItemHuman,
        wire.InputCommandCallerPermissionsItemModel,
      ]
      False -> [wire.InputCommandCallerPermissionsItemHuman]
    },
    command_id: name,
    skill_name:,
  ))
}

fn skill_name(selected: command.Command(context)) -> Option(String) {
  case selected.skill_activation {
    None -> None
    Some(_) ->
      case selected.name {
        "/skill:" <> name | "/" <> name -> Some(name)
        _ -> None
      }
  }
}

pub fn command_record(
  descriptor: Descriptor,
) -> Result(wire.CatalogLoadedCommandsItem, sdk_http_api.Failure) {
  case descriptor {
    Input(input) -> Ok(wire.CatalogLoadedCommandsItemInputCommand(input))
    Client(owner, binding, description, model_callable) -> {
      let failure =
        http_api.catalog_unavailable("invalid extension command descriptor")
      use operation <- result.try(
        client_api.wire_operation(binding.operation)
        |> result.replace_error(failure),
      )
      Ok(
        wire.CatalogLoadedCommandsItemHTTPCommand(wire.HTTPCommand(
          id: owner <> ":" <> binding.slash_name <> ":" <> binding.operation.id,
          slash_name: binding.slash_name,
          description:,
          arguments: binding.arguments,
          caller_permissions: case model_callable {
            True -> [
              wire.HTTPCommandCallerPermissionsItemHuman,
              wire.HTTPCommandCallerPermissionsItemModel,
            ]
            False -> [wire.HTTPCommandCallerPermissionsItemHuman]
          },
          delivery: case binding.delivery {
            client_api.Read -> wire.HTTPCommandDeliveryRead
            client_api.Mutation -> wire.HTTPCommandDeliveryMutation
          },
          operation:,
        )),
      )
    }
  }
}

pub fn as_native(
  command: wire.CatalogLoadedCommandsItem,
) -> wire.CatalogNativeCommandsItem {
  case command {
    wire.CatalogLoadedCommandsItemHTTPCommand(http) ->
      wire.CatalogNativeCommandsItemHTTPCommand(http)
    wire.CatalogLoadedCommandsItemInputCommand(input) ->
      wire.CatalogNativeCommandsItemInputCommand(input)
  }
}

/// Selected HTTP bindings and skill inputs, without preparing a composition.
pub fn native_commands(
  installed: List(extension.Extension),
  discovery: session_catalog.Snapshot,
) -> List(Descriptor) {
  // The harness base is in every session, whatever its selection.
  let bindings =
    installed
    |> list.filter(fn(item) {
      list.any(discovery.candidates, fn(candidate) {
        candidate.kind == capability_catalog.Extension
        && candidate.id == item.name
        && candidate.valid
        && candidate.eligible
        && candidate.effective_enabled
      })
    })
    |> list.prepend(base.contribution())
    |> list.flat_map(fn(item) {
      item.plugins
      |> list.flat_map(fn(plugin) {
        case plugin {
          extension.ClientPlugin(bindings) ->
            list.map(bindings, fn(binding) {
              Client(item.name, binding, item.description, False)
            })
          _ -> []
        }
      })
    })
  let skill_inputs =
    discovery.candidates
    |> list.filter(fn(candidate) {
      candidate.kind == capability_catalog.Skill
      && candidate.valid
      && candidate.eligible
      && candidate.effective_enabled
    })
    |> list.map(fn(candidate) {
      input_command(
        "skills",
        skills.command_name(candidate.title),
        candidate.description,
        command.skill_arguments(),
        True,
        skill_name: Some(candidate.title),
      )
    })
  list.append(bindings, skill_inputs)
}
