//// Session HTTP operations preserve admission decisions and session-owned execution.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_attachments
import albedo/assembly/composition/capability_catalog
import albedo/http/configuration/http_configuration
import albedo/http/configuration/http_wire
import albedo/http/connections/http_acp
import albedo/http/connections/http_catalog
import albedo/http/http_api
import albedo/http/sessions/http_session_actions
import albedo/http/sessions/http_session_inputs
import albedo/http/sessions/http_session_resource
import albedo/http/sessions/http_side_questions
import albedo/observation/context_snapshot
import albedo/platform/bus/bus
import albedo/platform/refusal.{type Refusal}
import albedo/records/history/conversation
import albedo/records/side_question
import albedo/records/storage/operations
import albedo/records/storage/requests
import albedo/records/storage/sessions/session_lookup
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo/session/registry/child_models
import albedo/session/session/creation as session_creation
import albedo/workspace/locations
import albedo_clock
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/profiles as configuration
import albedo_sdk/prompts
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

fn creation_failure(
  ledger: store.Store,
  id: String,
  failure: sdk_http_api.Failure,
  receipt: Option(operations.Receipt),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use record <- result.try(
    conversation.creation(ledger, id) |> result.map_error(refusal.unavailable),
  )
  use creation <- result.try(case record {
    None -> Ok(json.null())
    Some(record) -> http_session_resource.creation(record)
  })
  let status =
    option.map(receipt, fn(receipt) { receipt.http_status })
    |> option.unwrap(201)
  let admission =
    option.map(receipt, fn(receipt) { receipt.status })
    |> option.unwrap(operations.Accepted)
  let decision =
    json.object([
      #("kind", json.string("creation")),
      #("session_id", json.string(id)),
      #("admission", json.string(operations.status_name(admission))),
      #("http_status", json.int(status)),
      #("creation", creation),
      #(
        "decided_at",
        json.nullable(
          case receipt {
            Some(receipt) -> Some(receipt.created_at)
            None -> option.then(record, fn(record) { record.decided_at })
          },
          http_wire.timestamp,
        ),
      ),
      #(
        "deleted_at",
        json.nullable(
          option.then(record, fn(record) { record.deleted_at }),
          http_wire.timestamp,
        ),
      ),
    ])
  Ok(
    sdk_http_api.reply(
      failure.status,
      json.object([
        #("decision", decision),
        ..sdk_http_api.problem_fields(failure)
      ]),
    )
    |> response.set_header("content-type", "application/problem+json"),
  )
}

/// Network catalog verification happens in the HTTP caller, never the registry actor.
/// Existing IDs still reach the registry's normal retry/conflict decision.
fn blue_creation_preflight(
  config: Config,
  host: runtime.Runtime,
  ledger: store.Store,
  id: String,
  intent: session_creation.Intent,
  selection: Result(registry.CreationSelection, Refusal),
) -> Result(Nil, sdk_http_api.Failure) {
  let selected = case selection {
    Ok(value) -> option.then(value.model, option.from_result)
    Error(_) -> None
  }
  case intent {
    session_creation.NewSession(
      provider_profile: profile,
      model: model,
      cyber_access: Some("daybreak_blue"),
      ..,
    ) -> {
      use prior <- result.try(
        conversation.creation(ledger, id)
        |> result.map_error(refusal.unavailable),
      )
      case prior {
        Some(_) -> Ok(Nil)
        None ->
          case session_lookup.info(storage.host(ledger), id) {
            Ok(_) -> Ok(Nil)
            Error(refusal.SessionNotFound) ->
              verify_blue_access(config, host, id, profile, model, selected)
            Error(reason) -> Error(refusal.failure(reason))
          }
      }
    }
    _ -> Ok(Nil)
  }
}

fn verify_blue_access(
  config: Config,
  host: runtime.Runtime,
  id: String,
  profile: Option(String),
  model: Option(String),
  selected: Option(#(configuration.Provider, String)),
) -> Result(Nil, sdk_http_api.Failure) {
  use provider <- result.try(
    case selected {
      Some(#(provider, _)) -> Ok(provider)
      None ->
        case profile {
          Some(name) -> configuration.named(config.home, name)
          None -> configuration.active(config.home)
        }
    }
    |> result.map_error(fn(why) {
      refusal.failure(refusal.ProviderUnconfigured(why))
    }),
  )
  case
    runtime.cyber_access(
      host,
      id,
      config.home,
      provider.name,
      provider.extension,
      case selected {
        Some(#(_, model)) -> model
        None -> option.unwrap(model, provider.model)
      },
      provider.protocol,
    )
  {
    Ok(True) -> Ok(Nil)
    Ok(False) ->
      Error(refusal.unavailable(
        "Daybreak Blue unavailable for selected account/model",
      ))
    Error(reason) ->
      Error(refusal.unavailable("cannot verify Daybreak Blue: " <> reason))
  }
}

pub fn create(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.require_creation(req))
    use submitted <- result.try(http_api.creation(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use #(submitted, attachment) <- result.try(acp_creation(
      config,
      runtime.installed(host),
      ledger,
      id,
      submitted,
      req,
    ))
    // Resolved here, not in the registry: listing models can wait on an
    // endpoint. A missing parent is left for the registry to report.
    let choice = resolve_creation(config, host, ledger, submitted)
    use _ <- result.try(blue_creation_preflight(
      config,
      host,
      ledger,
      id,
      submitted,
      choice,
    ))
    use #(submitted, side_owner) <- result.try(resolve_side_creation(
      registry,
      ledger,
      id,
      submitted,
    ))
    let created =
      registry.create_session_identified(registry, id, submitted, choice)
    case side_owner, submitted {
      Some(worker), session_creation.SideQuestionSession(_, question, _, _) ->
        case read_side_creation_outcome(ledger, id, submitted, created) {
          Some(committed) ->
            session.settle_side_continuation(worker, question, id, committed)
          None -> Nil
        }
      _, _ -> Nil
    }
    case created {
      Error(refusal.SessionExists) ->
        creation_failure(
          ledger,
          id,
          refusal.failure(refusal.SessionExists),
          None,
        )
      Error(refusal.SessionDeleted) ->
        creation_failure(
          ledger,
          id,
          refusal.failure(refusal.SessionDeleted),
          None,
        )
      Error(reason) -> Error(refusal.failure(reason))
      Ok(receipt) if receipt.status != operations.Accepted ->
        creation_failure(
          ledger,
          id,
          http_session_inputs.rejection_failure(receipt),
          Some(receipt),
        )
      Ok(_) -> {
        use _ <- result.try(case attachment, submitted {
          Some(#(digest, catalogues)),
            session_creation.AcpSession(_, servers, _)
          ->
            http_acp.install_created(
              ledger,
              config.home,
              id,
              digest,
              servers,
              catalogues,
            )
          _, _ -> Ok(Nil)
        })
        use worker <- result.try(
          registry.lookup(registry, id)
          |> result.map_error(refusal.failure),
        )
        use captured <- result.try(
          session.capture(worker) |> result.map_error(refusal.failure),
        )
        use value <- result.try(http_session_resource.encode(
          config.token,
          host,
          captured,
          100,
        ))
        bus.invalidate(["/sessions", "/sessions/" <> id], [id], True)
        Ok(
          sdk_http_api.reply(201, value)
          |> response.set_header("location", "/sessions/" <> id),
        )
      }
    }
  }
  http_api.answer(outcome)
}

/// Freeze the imported revision and resolve model catalogs outside the registry.
fn resolve_creation(
  config: Config,
  host: runtime.Runtime,
  ledger: store.Store,
  intent: session_creation.Intent,
) -> Result(registry.CreationSelection, Refusal) {
  let prompt_inputs = case intent {
    session_creation.NewSession(prompts:, assistant_name:, ..)
    | session_creation.ChildSession(prompts:, assistant_name:, ..) -> #(
      prompts,
      assistant_name,
    )
    _ -> #(None, None)
  }
  use prompt_values <- result.try(case prompt_inputs.0 {
    None -> Ok(None)
    Some(value) ->
      prompts.validate(value)
      |> result.map(Some)
      |> result.map_error(refusal.Unavailable)
  })
  use _ <- result.try(
    http_session_actions.validate_assistant_name(Some(prompt_inputs.1)),
  )
  use model_choice <- result.try(case intent {
    session_creation.ChildSession(parent_id:, model:, ..) -> {
      use parent <- result.try(session_lookup.info(
        storage.host(ledger),
        parent_id,
      ))
      child_models.resolve(host, config.home, parent, option.unwrap(model, ""))
      |> result.map(fn(value) { Some(Ok(value)) })
    }
    session_creation.NewSession(model: Some(requested), provider_profile:, ..) -> {
      use profiles <- result.try(
        configuration.providers(config.home)
        |> result.map_error(refusal.ProviderUnconfigured),
      )
      let named =
        list.find(profiles, fn(provider) {
          string.starts_with(requested, provider.name <> "/")
        })
      use provider <- result.try(case named {
        Ok(provider) -> Ok(provider)
        Error(_) ->
          case provider_profile {
            Some(name) -> configuration.named(config.home, name)
            None -> configuration.active(config.home)
          }
          |> result.map_error(refusal.ProviderUnconfigured)
      })
      let base =
        session_info.Info(
          id: "",
          title: "",
          cwd: "",
          provider: provider.name,
          model: provider.model,
          protocol: provider.protocol,
          stage: session_info.Idle,
          last_assistant_at: None,
          effort: None,
          tier: None,
          fast: False,
          cyber_access: None,
          prompts: None,
          assistant_name: None,
        )
      child_models.resolve(host, config.home, base, requested)
      |> result.map(fn(value) { Some(Ok(value)) })
    }
    _ -> Ok(None)
  })
  Ok(registry.CreationSelection(prompt_values, prompt_inputs.1, model_choice))
}

// An ambiguous reply can follow a durable commit. Keep the claim until a
// retained decision proves whether this target consumed the continuation.
fn read_side_creation_outcome(
  ledger: store.Store,
  id: String,
  submitted: session_creation.Intent,
  outcome: Result(operations.Receipt, Refusal),
) -> Option(Bool) {
  case outcome {
    Ok(receipt) -> Some(receipt.status == operations.Accepted)
    Error(_) ->
      case conversation.creation(ledger, id) {
        Ok(Some(record)) ->
          Some(
            record.submitted
            == Some(session_creation.encode(submitted) |> json.to_string),
          )
        _ -> None
      }
  }
}

/// An ACP creation carries its attachment token and gets its overlay
/// identities here. The attachment is installed only by the request that
/// creates the session; a resend after the session exists recovers the
/// decision and installs nothing.
fn acp_creation(
  config: Config,
  installed: List(extension.Extension),
  ledger: store.Store,
  id: String,
  submitted: session_creation.Intent,
  req: request.Request(BitArray),
) -> Result(
  #(session_creation.Intent, Option(#(acp.Digest, acp_attachments.Catalogues))),
  sdk_http_api.Failure,
) {
  case submitted {
    session_creation.AcpSession(workspace, servers, _) -> {
      use digest <- result.try(http_api.require_attachment_token(req))
      use servers <- result.try(http_acp.resolve_servers(installed, servers))
      use identities <- result.try(
        acp.identities(config.home, servers)
        |> result.map_error(fn(reason) {
          refusal.failure(refusal.DaemonUnavailable(reason))
        }),
      )
      let fresh = case history.get(storage.host(ledger), id) {
        Ok(_) -> None
        Error(_) -> Some(digest)
      }
      // The overlay is checked strictly before the creation can commit; a
      // resend of an existing session's creation starts nothing.
      use catalogues <- result.try(case fresh {
        None -> Ok([])
        Some(_) ->
          case locations.workspace(workspace) {
            Ok(at) ->
              http_acp.probe_overlay(installed, servers, location.to_string(at))
            // The registry reports the workspace failure.
            Error(_) -> Ok([])
          }
      })
      Ok(#(
        session_creation.AcpSession(workspace, servers, identities),
        option.map(fresh, fn(attachment) { #(attachment, catalogues) }),
      ))
    }
    _ -> Ok(#(submitted, None))
  }
}

fn missing_session_decision(
  ledger: store.Store,
  id: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use creation <- result.try(
    conversation.creation(ledger, id) |> result.map_error(refusal.unavailable),
  )
  case creation {
    Some(record) if record.deleted_at != None ->
      creation_failure(
        ledger,
        id,
        refusal.failure(refusal.SessionDeleted),
        None,
      )
    _ -> {
      use receipt <- result.try(
        operations.lookup(ledger, id) |> result.map_error(refusal.unavailable),
      )
      case receipt {
        Some(receipt)
          if receipt.operation.kind == operations.Create
          && receipt.operation.target == id
          && receipt.status != operations.Accepted
        ->
          creation_failure(
            ledger,
            id,
            http_session_inputs.rejection_failure(receipt),
            Some(receipt),
          )
        _ -> Error(refusal.failure(refusal.SessionNotFound))
      }
    }
  }
}

pub type Representation {
  Snapshot
  Configuration
  Status
}

pub fn read(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  representation: Representation,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    let allowed = case representation {
      Snapshot -> ["tail"]
      Configuration | Status -> []
    }
    use parameters <- result.try(sdk_http_api.parameters(req, allowed))
    use _ <- result.try(sdk_http_api.accepts_json(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    case representation {
      Configuration -> {
        case conversation.capture(runtime.ledger(host), id) {
          Error(refusal.SessionNotFound) ->
            missing_session_decision(runtime.ledger(host), id)
          Error(reason) -> Error(refusal.failure(reason))
          Ok(captured) ->
            Ok(
              sdk_http_api.reply(
                200,
                http_configuration.encode(captured.configuration),
              )
              |> response.set_header(
                "etag",
                http_configuration.etag(captured.configuration),
              ),
            )
        }
      }
      Status -> get_status(config, registry, host, id)
      Snapshot -> get_snapshot(config, registry, host, id, parameters)
    }
  }
  http_api.answer(outcome)
}

fn get_status(
  config: Config,
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  case registry.lookup(registry, id) {
    Error(refusal.SessionNotFound) ->
      missing_session_decision(runtime.ledger(host), id)
    Error(reason) -> Error(refusal.failure(reason))
    Ok(worker) -> {
      use read <- result.try(
        session.status_read(worker) |> result.map_error(refusal.unavailable),
      )
      use glances <- result.try(case read.glances {
        // The stream has published them already: no composition read.
        Some(glances) -> Ok(glances)
        None ->
          runtime.observe_composition(host, config.home, id)
          |> result.map(fn(observed) { observed.glances })
          |> result.map_error(fn(failure) {
            refusal.failure(session_catalog.refuse(failure))
          })
      })
      Ok(sdk_http_api.reply(200, http_session_resource.status(read, glances)))
    }
  }
}

fn get_snapshot(
  config: Config,
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
  parameters: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  // A snapshot read is for its live state, so it carries history only when
  // asked; an `/events` follow replays the recent tail by default.
  use tail <- result.try(sdk_http_api.integer_parameter(
    parameters,
    "tail",
    0,
    200,
  ))
  case registry.lookup(registry, id) {
    Error(refusal.SessionNotFound) ->
      missing_session_decision(runtime.ledger(host), id)
    Error(reason) -> Error(refusal.failure(reason))
    Ok(worker) -> {
      use captured <- result.try(
        session.capture(worker) |> result.map_error(refusal.failure),
      )
      use value <- result.try(http_session_resource.encode(
        config.token,
        host,
        captured,
        tail,
      ))
      Ok(sdk_http_api.reply(200, value))
    }
  }
}

pub fn catalog(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["kind", "limit", "next"]),
    )
    use limit <- result.try(http_api.limit_parameter(parameters, 50))
    let kind = list.key_find(parameters, "kind") |> result.unwrap("")
    use _ <- result.try(
      case
        list.contains(
          ["", "extensions", "skills", "instructions", "mcp", "commands"],
          kind,
        )
      {
        True -> Ok(Nil)
        False -> Error(sdk_http_api.invalid("unknown catalog kind"))
      },
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use observed <- result.try(
      runtime.observe_catalog(host, config.home, id)
      |> result.map_error(fn(failure) {
        refusal.failure(session_catalog.refuse(failure))
      }),
    )
    let candidates = catalog_candidates(observed, kind)
    let #(commands, native_commands, command_revision) =
      catalog_commands(observed, host, kind)
    let binding = http_api.page_binding(req, parameters)
    let discovery_revision =
      result.map(observed.discovery, fn(discovery) { discovery.revision })
      |> result.unwrap("")
    use cursor <- result.try(parse_catalog_cursor(
      config.token,
      binding,
      parameters,
      discovery_revision,
      command_revision,
    ))
    let offset = catalog_offset(cursor, _)
    use shown_candidates <- result.try(http_api.bounded_catalog(
      list.drop(candidates, offset("discovery"))
        |> list.take(limit)
        |> list.map(http_catalog.encode),
      262_144,
    ))
    use shown_commands <- result.try(http_api.bounded_catalog(
      list.drop(commands, offset("loaded")) |> list.take(limit),
      262_144,
    ))
    let next = fn(section, position, total, revision) {
      catalog_next(config.token, binding, section, position, total, revision)
    }
    Ok(sdk_http_api.reply(
      200,
      json.object(
        list.append(
          [
            #(
              "discovery",
              catalog_discovery_json(
                observed,
                shown_candidates,
                offset("discovery"),
                next,
                list.length(candidates),
              ),
            ),
            #("discovery_failure", catalog_failure_json(observed)),
            #(
              "loaded",
              json.object([
                #(
                  "revision",
                  json.nullable(observed.loaded_revision, json.string),
                ),
                #(
                  "commands",
                  json.array(
                    case native_commands {
                      Some(_) -> []
                      None -> shown_commands
                    },
                    fn(value) { value },
                  ),
                ),
                #(
                  "next",
                  next(
                    "loaded",
                    offset("loaded") + list.length(shown_commands),
                    list.length(commands),
                    command_revision,
                  ),
                ),
              ]),
            ),
          ],
          case native_commands {
            None -> []
            Some(_) -> [
              #(
                "native_commands",
                json.array(shown_commands, fn(value) { value }),
              ),
            ]
          },
        ),
      ),
    ))
  }
  http_api.answer(outcome)
}

fn catalog_commands(
  observed: runtime.CatalogObservation,
  host: runtime.Runtime,
  kind: String,
) -> #(List(json.Json), Option(List(json.Json)), String) {
  let loaded_commands = case kind {
    "" | "commands" -> http_catalog.commands(observed)
    _ -> []
  }
  let native_commands = case observed.loaded_revision, observed.discovery {
    None, Ok(discovery) if kind == "" || kind == "commands" ->
      Some(http_catalog.native_commands(runtime.installed(host), discovery))
    _, _ -> None
  }
  let commands = option.unwrap(native_commands, loaded_commands)
  let command_revision =
    option.unwrap(observed.loaded_revision, {
      result.map(observed.discovery, fn(discovery) { discovery.revision })
      |> result.unwrap("unloaded")
    })
  #(commands, native_commands, command_revision)
}

fn catalog_offset(cursor: #(String, Int), section: String) -> Int {
  case cursor {
    #(name, offset) if name == section -> offset
    _ -> 0
  }
}

fn catalog_candidates(
  observed: runtime.CatalogObservation,
  kind: String,
) -> List(session_catalog.Candidate) {
  result.map(observed.discovery, fn(discovery) { discovery.candidates })
  |> result.unwrap([])
  |> list.filter(fn(candidate) {
    case kind {
      "" -> True
      "extensions" -> candidate.kind == capability_catalog.Extension
      "skills" -> candidate.kind == capability_catalog.Skill
      "instructions" -> candidate.kind == capability_catalog.Instruction
      "mcp" -> candidate.kind == capability_catalog.Mcp
      _ -> False
    }
  })
}

fn catalog_next(
  token: String,
  binding: String,
  section: String,
  position: Int,
  total: Int,
  revision: String,
) -> json.Json {
  case position < total {
    False -> json.null()
    True ->
      json.string(sdk_http_api.page_token(
        token,
        binding,
        json.to_string(
          json.object([
            #("section", json.string(section)),
            #("offset", json.int(position)),
            #("revision", json.string(revision)),
          ]),
        ),
      ))
  }
}

fn catalog_discovery_json(
  observed: runtime.CatalogObservation,
  shown_candidates: List(json.Json),
  offset: Int,
  next: fn(String, Int, Int, String) -> json.Json,
  total: Int,
) -> json.Json {
  case observed.discovery {
    Error(_) -> json.null()
    Ok(discovery) ->
      json.object([
        #("revision", json.string(discovery.revision)),
        #("workspace", json.string(discovery.workspace)),
        #("candidates", json.array(shown_candidates, fn(value) { value })),
        #(
          "diagnostics",
          json.array(list.take(discovery.diagnostics, 200), fn(detail) {
            sdk_http_api.reason(
              "discovery_diagnostic",
              sdk_http_api.scalar_prefix(detail, 256),
            )
          }),
        ),
        #(
          "next",
          next(
            "discovery",
            offset + list.length(shown_candidates),
            total,
            discovery.revision,
          ),
        ),
      ])
  }
}

fn catalog_failure_json(observed: runtime.CatalogObservation) -> json.Json {
  case observed.discovery {
    Ok(_) -> json.null()
    Error(reason) ->
      sdk_http_api.reason(
        "discovery_unavailable",
        session_catalog.failure_text(reason),
      )
  }
}

fn parse_catalog_cursor(
  token_secret: String,
  binding: String,
  parameters: List(#(String, String)),
  discovery_revision: String,
  command_revision: String,
) -> Result(#(String, Int), sdk_http_api.Failure) {
  case list.key_find(parameters, "next") {
    Error(_) -> Ok(#("", 0))
    Ok(token) -> {
      use state <- result.try(
        sdk_http_api.page_state(token_secret, binding, token)
        |> result.replace_error(sdk_http_api.invalid(
          "catalog continuation does not belong to this query",
        )),
      )
      use cursor <- result.try(
        json.parse(state, {
          use section <- decode.field("section", decode.string)
          use offset <- decode.field("offset", decode.int)
          use revision <- decode.field("revision", decode.string)
          decode.success(#(section, offset, revision))
        })
        |> result.replace_error(sdk_http_api.invalid(
          "invalid catalog continuation",
        )),
      )
      let revision = case cursor.0 {
        "discovery" -> discovery_revision
        "loaded" -> command_revision
        _ -> ""
      }
      use _ <- result.try(
        case cursor.1 >= 0 && revision != "" && cursor.2 == revision {
          True -> Ok(Nil)
          False -> Error(refusal.failure(refusal.CatalogContinuationChanged))
        },
      )
      Ok(#(cursor.0, cursor.1))
    }
  }
}

pub fn input(
  config: Config,
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.input(config, registry, id, input_id, req)
}

pub fn input_read(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.input_read(registry, id, input_id, req)
}

pub fn visit(
  config: Config,
  registry: Subject(Message),
  id: String,
  visit_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.visit(config, registry, id, visit_id, req)
}

pub fn cancel(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.cancel(registry, id, input_id, req)
}

/// `POST /sessions/{id}/inputs/{input_id}/hold`: hold a person's waiting
/// message while they edit it, or renew the hold. Nothing queued from it on is
/// read until the edit is saved or released, or the lease runs out unrenewed.
pub fn hold(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.hold(registry, id, input_id, req)
}

/// `DELETE /sessions/{id}/inputs/{input_id}/hold`: the message is read as it
/// is, in its place in the queue.
pub fn release(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.release(registry, id, input_id, req)
}

/// `POST /sessions/{id}/inputs/{input_id}/edit`: a message body put in place
/// of the person's message still waiting under `input_id`, which keeps its id
/// and its place in the queue and is no longer held.
pub fn edit(
  config: Config,
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.edit(config, registry, id, input_id, req)
}

pub fn interrupt(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_inputs.interrupt(registry, id, req)
}

pub type ContextRead {
  Summary
  Section(snapshot_id: String, section_id: String)
  Requests
}

pub fn context(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
  representation: ContextRead,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    let allowed = case representation {
      Summary -> []
      Section(..) -> ["page"]
      Requests -> ["after", "since_ms", "limit", "next"]
    }
    use parameters <- result.try(http_api.json_parameters(req, allowed))
    case representation {
      Requests -> {
        use _ <- result.try(
          case
            list.key_find(parameters, "after"),
            list.key_find(parameters, "next")
          {
            Ok(_), Ok(_) ->
              Error(sdk_http_api.invalid("choose after or next, not both"))
            _, _ -> Ok(Nil)
          },
        )
        use host <- result.try(
          registry.host(registry) |> result.map_error(refusal.failure),
        )
        use _ <- result.try(
          session_lookup.info(storage.host(runtime.ledger(host)), id)
          |> result.map_error(refusal.failure),
        )
        use limit <- result.try(http_api.limit_parameter(parameters, 50))
        use after <- result.try(sdk_http_api.integer_parameter(
          parameters,
          "after",
          0,
          9_007_199_254_740_991,
        ))
        use since_ms <- result.try(sdk_http_api.integer_parameter(
          parameters,
          "since_ms",
          0,
          9_007_199_254_740_991,
        ))
        use after <- result.try(http_api.page_offset(
          config.token,
          req,
          parameters,
          "",
          after,
        ))
        use page <- result.try(
          requests.page(runtime.ledger(host), id, after, since_ms, limit + 1)
          |> result.map_error(refusal.unavailable),
        )
        let shown = list.take(page.0, limit)
        let next = case list.length(page.0) > limit, list.last(shown) {
          True, Ok(last) ->
            http_api.continuation(config.token, req, parameters, "", last.id)
          _, _ -> json.null()
        }
        Ok(sdk_http_api.reply(
          200,
          json.object([
            #("items", json.array(shown, http_wire.request)),
            #("next", next),
          ]),
        ))
      }
      Summary | Section(..) ->
        context_summary_or_section(registry, id, representation, parameters)
    }
  }
  http_api.answer(outcome)
}

fn context_summary_or_section(
  registry: Subject(Message),
  id: String,
  representation: ContextRead,
  parameters: List(#(String, String)),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use worker <- result.try(
    registry.lookup(registry, id) |> result.map_error(refusal.failure),
  )
  let expected = case representation {
    Section(snapshot_id, _) -> Some(snapshot_id)
    _ -> None
  }
  use _ <- result.try(case representation, list.key_find(parameters, "page") {
    Section(..), Error(_) -> Error(sdk_http_api.invalid("page is required"))
    _, _ -> Ok(Nil)
  })
  use snapshot <- result.try(
    session.prepared_context(worker, expected)
    |> result.map_error(fn(reason) {
      case reason {
        refusal.ContextChanged -> refusal.failure(refusal.ContextSummaryChanged)
        _ -> refusal.failure(reason)
      }
    }),
  )
  case representation {
    Section(_, section) -> {
      use page <- result.try(sdk_http_api.integer_parameter(
        parameters,
        "page",
        0,
        9_007_199_254_740_991,
      ))
      use section <- result.try(
        context_snapshot.page(snapshot, section, page)
        |> result.map_error(fn(reason) {
          refusal.failure(refusal.ContextSectionUnknown(reason))
        }),
      )
      Ok(sdk_http_api.reply(200, http_wire.context_page(section)))
    }
    _ -> {
      use window <- result.try(
        session.read_compact_at(worker) |> result.map_error(refusal.unavailable),
      )
      Ok(sdk_http_api.reply(200, http_wire.context(snapshot, window)))
    }
  }
}

pub fn patch(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.patch(registry, id, req)
}

pub fn fast_mode(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.fast_mode(registry, id, req)
}

pub fn tier(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.tier(registry, id, req)
}

pub fn delete(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.delete(config, registry, id, req)
}

/// The window a session compacts against: its own, else its model's.
pub fn media(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.media(registry, id, req)
}

pub fn shake(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.shake(registry, id, req)
}

/// Cut a session back to before a user message. The removed tail stays in an
/// archived session of its own, named in the answer.
pub fn rewind(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.rewind(registry, id, req)
}

pub fn upgrade(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.upgrade(registry, id, req)
}

/// Replaces the session's kernel with an empty one, stopping the running turn
/// first; the reply waits until the old kernel has stopped.
pub fn restart(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.restart(registry, id, req)
}

pub fn compaction(
  registry: Subject(Message),
  id: String,
  action_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.compaction(registry, id, action_id, req)
}

pub fn reload(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.reload(registry, id, req)
}

pub fn retitle(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_session_actions.retitle(registry, id, req)
}

fn resolve_side_creation(
  registry: Subject(Message),
  ledger: store.Store,
  id: String,
  intent: session_creation.Intent,
) -> Result(
  #(session_creation.Intent, Option(session.Session)),
  sdk_http_api.Failure,
) {
  case intent {
    session_creation.SideQuestionSession(source, question, name, _) -> {
      use _ <- result.try(
        case operations.validate_id(id, albedo_clock.system_ms()) {
          Ok(_) -> Ok(Nil)
          Error(reason) ->
            require_retained_creation(ledger, id, refusal.failure(reason))
        },
      )
      use owner <- result.try(
        registry.existing(registry, source)
        |> result.map_error(refusal.failure),
      )
      let claim = case owner {
        Some(worker) -> session.claim_side_continuation(worker, question, id)
        None -> Error(side_question.NotFound)
      }
      case claim {
        Ok(promotion) ->
          Ok(#(
            session_creation.SideQuestionSession(
              source,
              question,
              name,
              Some(promotion),
            ),
            owner,
          ))
        Error(reason) -> {
          // Retained identity decisions must remain readable after the exchange is gone.
          use _ <- result.try(require_retained_creation(
            ledger,
            id,
            http_side_questions.failure(reason),
          ))
          Ok(#(intent, None))
        }
      }
    }
    _ -> Ok(#(intent, None))
  }
}

fn require_retained_creation(
  ledger: store.Store,
  id: String,
  missing: sdk_http_api.Failure,
) -> Result(Nil, sdk_http_api.Failure) {
  use receipt <- result.try(
    operations.lookup(ledger, id) |> result.map_error(refusal.unavailable),
  )
  use record <- result.try(
    conversation.creation(ledger, id) |> result.map_error(refusal.unavailable),
  )
  case receipt, record {
    Some(_), _ | _, Some(_) -> Ok(Nil)
    _, _ -> Error(missing)
  }
}
