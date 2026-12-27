//// Protocol 3 catalog encoding from native discovery facts.

import albedo/assembly/composition/capability_catalog
import albedo/assembly/composition/shelves
import albedo/kernel/commands/base
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo_bytes/scalars
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/skills/catalog as skills
import gleam/dict
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

/// Global extension switches, independent of any session or loaded kernel.
pub fn global_extensions(
  host: runtime.Runtime,
  enabled: List(extension.Extension),
) -> json.Json {
  let active = dict.from_list(list.map(enabled, fn(item) { #(item.name, Nil) }))
  let installed =
    list.map(runtime.installed(host), fn(item) {
      json.object([
        #("id", json.string(item.name)),
        #("title", json.string(shelves.title(item))),
        #("description", json.string(item.description)),
        #("requires", json.array(item.requires, json.string)),
        #("enabled", json.bool(dict.has_key(active, item.name))),
        #("quarantined", json.bool(False)),
        #("diagnostic", json.null()),
      ])
    })
  let quarantined =
    list.map(runtime.quarantined(host), fn(item) {
      json.object([
        #("id", json.string(item.name)),
        #("title", json.string(scalars.take(item.name, 256))),
        #("description", json.string(item.description)),
        #("requires", json.array([], json.string)),
        #("enabled", json.bool(False)),
        #("quarantined", json.bool(True)),
        #("diagnostic", json.string(item.reason)),
      ])
    })
  json.array(list.append(installed, quarantined), fn(item) { item })
}

pub fn encode(candidate: session_catalog.Candidate) -> json.Json {
  json.object([
    #("id", json.string(candidate.id)),
    #("kind", json.string(capability_catalog.kind_name(candidate.kind))),
    #("title", json.string(candidate.title)),
    #("description", json.string(candidate.description)),
    #("source", json.string(candidate.source)),
    #("resolved_source", json.nullable(candidate.resolved_source, json.string)),
    #("preference_key", json.nullable(candidate.preference_key, json.string)),
    #("valid", json.bool(candidate.valid)),
    #("eligible", json.bool(candidate.eligible)),
    #("effective_enabled", json.bool(candidate.effective_enabled)),
    #(
      "global_preference",
      json.nullable(candidate.global_preference, json.bool),
    ),
    #("session_override", json.nullable(candidate.session_override, json.bool)),
    #("shadowed_by", json.nullable(candidate.shadowed_by, json.string)),
    #("dependencies", json.array(candidate.dependencies, json.string)),
    #(
      "quarantined",
      json.bool(
        option.then(candidate.metadata, fn(metadata) { metadata.quarantined })
        != None,
      ),
    ),
    #(
      "diagnostic",
      json.nullable(candidate.diagnostic, sdk_http_api.reason(
        "candidate_unavailable",
        _,
      )),
    ),
    #(
      "extension",
      json.nullable(candidate.metadata, fn(summary) {
        json.object([
          #("shelf", json.string(shelves.shelf(candidate.id, summary.plugins))),
          #(
            "summary",
            json.nullable(shelves.summary(candidate.id), json.string),
          ),
          #("context", json.bool(summary.context)),
          #("tools", json.array(summary.tools, json.string)),
          #("python_modules", json.array(summary.python_modules, json.string)),
          #("plugins", json.array(summary.plugins, json.string)),
        ])
      }),
    ),
  ])
}

fn argument(argument: command.Argument) -> json.Json {
  client_api.field(client_api.Field(
    argument.name,
    argument.name,
    case argument.choices {
      [] -> client_api.Text
      _ -> client_api.Choice
    },
    argument.required,
    json.null(),
    list.map(argument.choices, fn(value) { #(json.string(value), value) }),
    argument.description,
    None,
  ))
}

pub fn commands(observed: runtime.CatalogObservation) -> List(json.Json) {
  let declared =
    observed.client_commands
    |> list.map(fn(entry) {
      client_command(
        entry.0,
        entry.1,
        entry.2.description,
        entry.2.model_callable,
      )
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
) -> json.Json {
  json.object([
    #("id", json.string(owner <> ":" <> name)),
    #("slash_name", json.string(name)),
    #("description", json.string(description)),
    #("arguments", json.array(arguments, argument)),
    #(
      "caller_permissions",
      json.array(
        case model_callable {
          True -> ["human", "model"]
          False -> ["human"]
        },
        json.string,
      ),
    ),
    #("delivery", json.string("input")),
    #("command_id", json.string(name)),
    ..case skill_name {
      None -> []
      Some(name) -> [#("skill_name", json.string(name))]
    }
  ])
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

fn client_command(
  owner: String,
  binding: client_api.Command,
  description: String,
  model_callable: Bool,
) -> json.Json {
  json.object([
    #(
      "id",
      json.string(
        owner <> ":" <> binding.slash_name <> ":" <> binding.operation.id,
      ),
    ),
    #("slash_name", json.string(binding.slash_name)),
    #("description", json.string(description)),
    #("arguments", json.array(binding.arguments, client_api.field)),
    #(
      "caller_permissions",
      json.array(
        case model_callable {
          True -> ["human", "model"]
          False -> ["human"]
        },
        json.string,
      ),
    ),
    #(
      "delivery",
      json.string(case binding.delivery {
        client_api.Read -> "read"
        client_api.Mutation -> "mutation"
      }),
    ),
    #("operation", client_api.operation(binding.operation)),
  ])
}

/// Selected HTTP bindings and skill inputs, without preparing a composition.
pub fn native_commands(
  installed: List(extension.Extension),
  discovery: session_catalog.Snapshot,
) -> List(json.Json) {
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
              client_command(item.name, binding, item.description, False)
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
