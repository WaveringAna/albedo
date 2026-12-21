//// Session configuration patching, workspace moves, lifecycle actions, and
//// operational HTTP handlers for `albedo/http/http_sessions`.

import albedo/acp/acp
import albedo/acp/acp_attachments
import albedo/history/conversation
import albedo/http/http_acp
import albedo/http/http_api
import albedo/http/http_configuration
import albedo/http/http_wire
import albedo/observation/bus
import albedo/refusal.{type Refusal}
import albedo/runtime
import albedo/session
import albedo/session/compaction_action
import albedo/session/family
import albedo/session/registry.{type Config, type Message, SessionDeleted}
import albedo/session/session_configuration
import albedo/session/session_deletion
import albedo/session/session_lookup
import albedo/session/session_workspace
import albedo/storage/mail
import albedo/storage/operations
import albedo/usage/usage
import albedo_sdk/cache_ttl
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/prompts
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{Get, Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import mist

pub fn validate_assistant_name(
  value: Option(Option(String)),
) -> Result(Nil, Refusal) {
  case value {
    None | Some(None) -> Ok(Nil)
    Some(Some(name)) ->
      case
        string.code_unit_size(name) <= 128
        && session_configuration.clean_name(name) == Some(name)
      {
        True -> Ok(Nil)
        False ->
          Error(refusal.Unavailable(
            "assistant_name must be display-safe and at most 128 UTF-8 bytes",
          ))
      }
  }
}

pub fn visit(
  _config: Config,
  registry: Subject(Message),
  id: String,
  visit_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use visit <- result.try(
      session_configuration.visit(runtime.ledger(host), id, visit_id)
      |> result.map_error(refusal.failure),
    )
    case visit.1 {
      True -> bus.invalidate(["/sessions", "/sessions/" <> id], [id], True)
      False -> Nil
    }
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("visit_id", json.string(visit.0.visit_id)),
        #("session_id", json.string(visit.0.session_id)),
        #("opens", json.int(visit.0.opens)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// Name and preferences are not execution; the selection, the model, and the
/// workspace are.
fn changes_execution(change: http_configuration.Change) -> Bool {
  case change {
    http_configuration.Move(..) -> True
    http_configuration.Edit(patch) ->
      patch.provider_profile != None
      || patch.model != None
      || patch.effort != None
      || patch.prompts != None
      || patch.cyber_access != None
      || patch.context_window != None
      || patch.selection
      != session_configuration.SelectionPatch(None, None, None, None)
  }
}

/// An attachment token covers only extensions that are installed compaction
/// strategies.
fn only_compaction_changes(
  changes: dict.Dict(String, Option(Bool)),
  host: runtime.Runtime,
) -> Bool {
  let strategies =
    runtime.installed(host)
    |> list.filter(fn(item) { extension.compaction([item]) != None })
    |> list.map(fn(item) { item.name })
  changes
  |> dict.keys
  |> list.all(fn(name) { list.contains(strategies, name) })
}

pub fn patch(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use change <- result.try(http_configuration.change(req))
    use token <- result.try(http_api.attachment_token(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let attachment = case http_configuration.attachment_scope(change) {
      http_configuration.Execution -> token
      http_configuration.Extensions(changes) ->
        case only_compaction_changes(changes, host) {
          True -> token
          False -> None
        }
      http_configuration.Forbidden -> None
    }
    use _ <- result.try(case changes_execution(change) && attachment == None {
      True -> http_acp.guard(registry, id)
      False -> Ok(Nil)
    })
    use observed <- result.try(
      conversation.capture(runtime.ledger(host), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(sdk_http_api.require_match(
      req,
      http_configuration.etag(observed.configuration),
    ))
    let version =
      session_configuration.Version(
        observed.configuration.revision,
        observed.family.revision,
      )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use changed <- result.try(apply_patch_change(
      registry,
      host,
      id,
      http_configuration.family_revision(observed.configuration),
      version,
      worker,
      change,
      attachment,
    ))
    let base = [
      #("resource", http_configuration.resource(changed.0.configuration)),
      #(
        "application",
        json.object([
          #(
            "desired_revision",
            json.string(changed.0.composition.desired_revision),
          ),
          #(
            "loaded_revision",
            json.nullable(changed.0.composition.loaded_revision, json.string),
          ),
          #("needs_reload", json.bool(changed.0.composition.needs_reload)),
        ]),
      ),
    ]
    let fields = case change {
      http_configuration.Move(..) -> list.append(base, [#("move", changed.1)])
      http_configuration.Edit(..) -> base
    }
    Ok(
      sdk_http_api.reply(200, json.object(fields))
      |> response.set_header(
        "etag",
        http_configuration.etag(changed.0.configuration),
      ),
    )
  }
  http_api.answer(outcome)
}

pub fn fast_mode(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    case req.method {
      Patch -> {
        // Fast mode changes how turns run and what they cost, so an ACP
        // session's editor owns it, as it owns the model.
        use _ <- result.try(http_acp.guard_unless_holder(registry, id, req))
        use state <- result.try(
          sdk_http_api.body(req, ["state"], {
            use state <- decode.field("state", decode.string)
            decode.success(state)
          })
          |> result.replace_error(sdk_http_api.invalid(
            "state must be on, off, or toggle",
          )),
        )
        use _ <- result.try(case state {
          "on" | "off" | "toggle" -> Ok(Nil)
          _ -> Error(sdk_http_api.invalid("state must be on, off, or toggle"))
        })
        use host <- result.try(
          registry.host(registry) |> result.map_error(refusal.failure),
        )
        use observed <- result.try(
          conversation.capture(runtime.ledger(host), id)
          |> result.map_error(refusal.failure),
        )
        use _ <- result.try(sdk_http_api.require_match(
          req,
          http_configuration.etag(observed.configuration),
        ))
        // Invert the configuration protected by If-Match, not a client-side
        // snapshot. The session owner checks this version again before saving.
        let enabled = case state {
          "on" -> True
          "off" -> False
          _ -> !observed.configuration.fast
        }
        let version =
          session_configuration.Version(
            observed.configuration.revision,
            observed.family.revision,
          )
        use _ <- result.try(
          session.change_configuration(
            worker,
            version,
            session_configuration.Patch(
              name: None,
              provider_profile: None,
              model: None,
              effort: None,
              tier: None,
              fast: Some(enabled),
              cyber_access: None,
              context_window: None,
              pinned: None,
              archived: None,
              pin_before: None,
              selection: session_configuration.SelectionPatch(
                None,
                None,
                None,
                None,
              ),
              catalog_revision: None,
              prompts: None,
              assistant_name: None,
              live_output: None,
            ),
            None,
          )
          |> result.map_error(refusal.failure),
        )
        use #(body, configuration) <- result.try(
          session.read_fast_resource(worker)
          |> result.map_error(refusal.unavailable),
        )
        Ok(
          sdk_http_api.reply(200, body)
          |> response.set_header("etag", http_configuration.etag(configuration)),
        )
      }
      _ -> Error(sdk_http_api.invalid("fast-mode supports GET and PATCH"))
    }
  }
  http_api.answer(outcome)
}

pub fn tier(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    case req.method {
      Get -> {
        use #(body, configuration) <- result.try(
          session.read_tier_resource(worker)
          |> result.map_error(refusal.unavailable),
        )
        Ok(
          sdk_http_api.reply(200, body)
          |> response.set_header("etag", http_configuration.etag(configuration)),
        )
      }
      _ -> Error(sdk_http_api.invalid("tier supports GET"))
    }
  }
  http_api.answer(outcome)
}

pub fn delete(
  config: Config,
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use parameters <- result.try(
      http_api.json_parameters(req, ["scope", "family_revision"]),
    )
    let scope = list.key_find(parameters, "scope") |> result.unwrap("leaf")
    use _ <- result.try(case scope {
      "leaf" | "subtree" -> Ok(Nil)
      _ -> Error(sdk_http_api.invalid("scope must be leaf or subtree"))
    })
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use observed <- result.try(
      conversation.capture(runtime.ledger(host), id)
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(sdk_http_api.require_match(
      req,
      http_configuration.etag(observed.configuration),
    ))
    use _ <- result.try(
      case scope, list.key_find(parameters, "family_revision") {
        "subtree", Error(_) ->
          Error(sdk_http_api.invalid(
            "subtree deletion requires family_revision",
          ))
        _, Ok(revision) ->
          case
            revision
            == http_configuration.family_revision(observed.configuration)
          {
            True -> Ok(Nil)
            False -> Error(refusal.failure(refusal.FamilyChanged))
          }
        _, _ -> Ok(Nil)
      },
    )
    use deleted <- result.try(
      session_deletion.execute(
        host,
        config.home,
        family.DeletionRequest(
          id,
          observed.configuration.revision,
          observed.family.revision,
          scope == "subtree",
        ),
        fn(deleted) { process.send(registry, SessionDeleted(deleted)) },
      )
      |> result.map_error(refusal.failure),
    )
    list.each(deleted.deleted_ids, acp_attachments.forget)
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #(
          "state",
          json.string(case deleted.remaining_count {
            0 -> "complete"
            _ -> "partial"
          }),
        ),
        #("deleted_count", json.int(deleted.deleted_count)),
        #("remaining_count", json.int(deleted.remaining_count)),
        #("deleted_ids", json.array(deleted.deleted_ids, json.string)),
        #(
          "remaining",
          json.array(deleted.remaining, fn(item) {
            json.object([
              #("id", json.string(item.0)),
              #("reason", sdk_http_api.reason("deletion_failed", item.1)),
            ])
          }),
        ),
        #("truncated", json.bool(deleted.truncated)),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// The window a session compacts against: its own, else its model's.
pub fn media(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    shaken(registry, id, [])
  })
}

pub fn shake(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use media <- result.try(
      sdk_http_api.body(req, ["media"], {
        use media <- decode.field(
          "media",
          sdk_http_api.bounded_string(4096, True),
        )
        decode.success(media)
      }),
    )
    shaken(
      registry,
      id,
      media
        |> string.replace(",", " ")
        |> string.split(" ")
        |> list.filter(fn(word) { word != "" }),
    )
  })
}

fn shaken(
  registry: Subject(Message),
  id: String,
  selectors: List(String),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  use _ <- result.try(
    session_lookup.info(storage.host(runtime.ledger(host)), id)
    |> result.map_error(refusal.failure),
  )
  use worker <- result.try(
    registry.lookup(registry, id) |> result.map_error(refusal.failure),
  )
  session.shake(worker, selectors)
  |> result.map(sdk_http_api.reply(200, _))
  |> result.map_error(fn(reason) {
    refusal.failure(refusal.ShakeRefused(reason))
  })
}

/// Cut a session back to before a user message. The removed tail stays in an
/// archived session of its own, named in the answer.
pub fn rewind(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use #(checkpoint, wanted) <- result.try(
      sdk_http_api.body(req, ["checkpoint_id", "summary"], {
        use checkpoint <- decode.field(
          "checkpoint_id",
          sdk_http_api.bounded_string(512, True),
        )
        use wanted <- decode.optional_field(
          "summary",
          None,
          decode.optional(
            sdk_http_api.object(["instructions"], {
              decode.optional_field(
                "instructions",
                None,
                decode.optional(sdk_http_api.bounded_string(4096, False)),
                decode.success,
              )
            }),
          ),
        )
        decode.success(#(checkpoint, wanted))
      }),
    )
    use checkpoint <- result.try(
      int.parse(checkpoint)
      |> result.replace_error(refusal.failure(refusal.CheckpointNotFound)),
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use summary <- result.try(case wanted {
      None -> Ok(None)
      Some(instructions) ->
        session.summarize_tail(worker, checkpoint, instructions)
        |> result.map(Some)
        |> result.map_error(summary_failure)
    })
    use rewound <- result.try(
      session.rewind(worker, mail.new_id(), checkpoint, summary)
      |> result.map_error(refusal.failure),
    )
    registry.adopt(registry, rewound.archive_id)
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #("archive_session_id", json.string(rewound.archive_id)),
        #("input", json.nullable(rewound.input, json.string)),
        #("summary", json.nullable(summary, fn(done) { json.string(done.0) })),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// A summary that could not be written leaves the session as it was; what the
/// model said is the reason.
fn summary_failure(error: Refusal) -> sdk_http_api.Failure {
  case error {
    refusal.Busy(_) | refusal.CheckpointNotFound -> refusal.failure(error)
    _ -> refusal.failure(refusal.RewindSummaryFailed(refusal.explain(error)))
  }
}

pub fn upgrade(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use report <- result.try(
      session.upgrade_kernel(worker) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([
        #(
          "old_build",
          json.nullable(
            option.then(report.old, fn(value) { value.build }),
            json.string,
          ),
        ),
        #(
          "new_build",
          json.nullable(
            option.then(report.new, fn(value) { value.build }),
            json.string,
          ),
        ),
        #("state", json.string(report.state)),
        #(
          "old_kernel_id",
          json.nullable(
            option.map(report.old, fn(value) { value.instance_id }),
            json.string,
          ),
        ),
        #(
          "new_kernel_id",
          json.nullable(
            option.map(report.new, fn(value) { value.instance_id }),
            json.string,
          ),
        ),
        #(
          "stopped_jobs",
          json.array(report.stopped_jobs, fn(id) {
            json.object([
              #("id", json.string(id)),
              #(
                "reason",
                sdk_http_api.reason(
                  "kernel_upgrade",
                  "the previous kernel was stopped during upgrade",
                ),
              ),
            ])
          }),
        ),
        #(
          "warnings",
          json.array(list.take(report.warnings, 200), sdk_http_api.reason(
            "kernel_upgrade_warning",
            _,
          )),
        ),
        #(
          "failure",
          json.nullable(report.failure, sdk_http_api.reason(
            "kernel_upgrade_failed",
            _,
          )),
        ),
      ]),
    ))
  }
  http_api.answer(outcome)
}

/// Replaces the session's kernel with an empty one, stopping the running turn
/// first; the reply waits until the old kernel has stopped.
pub fn restart(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session_lookup.info(storage.host(runtime.ledger(host)), id)
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use report <- result.try(
      session.restart_kernel(worker, None)
      |> result.map_error(fn(reason) {
        refusal.failure(refusal.KernelRestartFailed(reason))
      }),
    )
    Ok(sdk_http_api.reply(200, session.kernel_restart_json(report)))
  }
  http_api.answer(outcome)
}

pub fn compaction(
  registry: Subject(Message),
  id: String,
  action_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(http_acp.guard_unless_holder(registry, id, req))
    case req.method {
      http.Get -> get_compaction(host, id, action_id)
      _ -> put_compaction(registry, host, id, action_id, req)
    }
  }
  http_api.answer(outcome)
}

fn get_compaction(
  host: runtime.Runtime,
  id: String,
  action_id: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use receipt <- result.try(
    operations.lookup(runtime.ledger(host), action_id)
    |> result.map_error(refusal.unavailable),
  )
  case receipt {
    Some(receipt)
      if receipt.operation.kind == operations.Recorded("compaction")
      && receipt.operation.target == id
    -> Ok(sdk_http_api.raw(200, receipt.response))
    _ -> {
      use _ <- result.try(
        operations.validate_id(action_id, usage.now())
        |> result.map_error(refusal.failure),
      )
      Error(refusal.failure(refusal.CompactionUnknown))
    }
  }
}

fn put_compaction(
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
  action_id: String,
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use strategy <- result.try(
    sdk_http_api.body(req, ["strategy"], {
      decode.optional_field(
        "strategy",
        None,
        decode.map(sdk_http_api.bounded_string(256, True), Some),
        decode.success,
      )
    }),
  )
  // Check retained identity before mutable admission, including deletion.
  let intent = compaction_action.request(action_id, id, strategy)
  use previous <- result.try(
    operations.check(runtime.ledger(host), intent)
    |> result.map_error(refusal.failure),
  )
  use receipt <- result.try(case previous {
    Some(receipt) -> Ok(receipt)
    None -> {
      use worker <- result.try(
        registry.lookup(registry, id) |> result.map_error(refusal.failure),
      )
      session.admit_compaction(worker, action_id, strategy)
      |> result.map_error(refusal.failure)
    }
  })
  Ok(sdk_http_api.raw(receipt.http_status, receipt.response))
}

pub fn reload(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(http_acp.guard(registry, id))
    use target <- result.try(sdk_http_api.body(
      req,
      ["target"],
      decode.optional_field("target", "both", decode.string, decode.success),
    ))
    use _ <- result.try(
      case list.contains(["session", "models", "both"], target) {
        True -> Ok(Nil)
        False ->
          Error(sdk_http_api.invalid(
            "reload target must be session, models or both",
          ))
      },
    )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    reload_session_and_models(registry, host, id, target)
  }
  http_api.answer(outcome)
}

fn reload_session_and_models(
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
  target: String,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use session_result <- result.try(case target {
    "models" -> Ok(json.null())
    _ -> reload_session_part(registry, host, id)
  })
  use models <- result.try(case target {
    "session" -> Ok([])
    _ ->
      runtime.reload_catalogs(host, id)
      |> result.map_error(refusal.unavailable)
  })
  let cache_policy = case target {
    "session" -> json.null()
    _ -> reload_cache_policy_json()
  }
  Ok(sdk_http_api.reply(
    200,
    json.object([
      #("session", session_result),
      #("cache_policy", cache_policy),
      #("models", json.array(list.take(models, 200), model_reload_json)),
    ]),
  ))
}

fn reload_session_part(
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
) -> Result(json.Json, sdk_http_api.Failure) {
  use worker <- result.try(
    registry.lookup(registry, id) |> result.map_error(refusal.failure),
  )
  let changed = session.reload(worker)
  let observed = runtime.observe_loaded(host, id, waiting: 5000)
  let loaded_revision = case changed {
    Ok(value) -> value.loaded_revision
    Error(_) ->
      observed
      |> result.map(fn(value) { value.loaded_revision })
      |> result.unwrap(None)
  }
  let kernel =
    observed
    |> result.map(fn(value) { value.kernel })
    |> result.unwrap(None)
  let warnings = case changed {
    Ok(value) ->
      list.append(value.warnings, case observed {
        Ok(_) -> []
        Error(reason) -> [
          "reloaded, but kernel observation failed: " <> reason,
        ]
      })
    Error(_) -> []
  }
  Ok(
    json.object([
      #(
        "state",
        json.string(case changed {
          Ok(_) -> "applied"
          Error(_) -> "failed"
        }),
      ),
      #("loaded_revision", json.nullable(loaded_revision, json.string)),
      #(
        "restart_required",
        json.bool(
          option.map(kernel, fn(kernel) { kernel.stale != None })
          |> option.unwrap(False),
        ),
      ),
      #(
        "warnings",
        json.array(list.take(warnings, 100), sdk_http_api.reason(
          "reload_warning",
          _,
        )),
      ),
      #("failure", case changed {
        Ok(_) -> json.null()
        Error(reason) -> sdk_http_api.reason("session_reload_failed", reason)
      }),
    ]),
  )
}

fn reload_cache_policy_json() -> json.Json {
  let reloaded = cache_ttl.reload()
  json.object([
    #(
      "state",
      json.string(case reloaded {
        Ok(_) -> "refreshed"
        Error(_) -> "failed"
      }),
    ),
    #("failure", case reloaded {
      Ok(_) -> json.null()
      Error(reason) -> sdk_http_api.reason("cache_policy_reload_failed", reason)
    }),
  ])
}

fn model_reload_json(model: #(String, Result(Nil, String))) -> json.Json {
  json.object([
    #("provider", json.string(model.0)),
    #(
      "state",
      json.string(case model.1 {
        Ok(_) -> "refreshed"
        Error(_) -> "failed"
      }),
    ),
    #("observed_at", case model.1 {
      Ok(_) -> http_wire.timestamp(usage.now())
      Error(_) -> json.null()
    }),
    #("failure", case model.1 {
      Ok(_) -> json.null()
      Error(reason) -> sdk_http_api.reason("model_reload_failed", reason)
    }),
  ])
}

fn apply_patch_change(
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
  family_revision: String,
  version: session_configuration.Version,
  worker: session.Session,
  change: http_configuration.Change,
  attachment: Option(acp.Digest),
) -> Result(#(session.Capture, json.Json), sdk_http_api.Failure) {
  case change {
    http_configuration.Edit(patch) ->
      apply_configuration_edit(worker, version, patch, attachment)
    http_configuration.Move(workspace, revision) -> {
      use _ <- result.try(case revision == family_revision {
        True -> Ok(Nil)
        False -> Error(refusal.failure(refusal.FamilyChanged))
      })
      use recorded <- result.try(
        session.change_workspace(
          worker,
          session_workspace.Request(id, version, workspace),
        )
        |> result.map_error(fn(failure) {
          case failure {
            session_workspace.Destination(failure) ->
              http_api.workspace_failure(failure)
            session_workspace.Native(reason) -> refusal.failure(reason)
          }
        }),
      )
      use warnings <- result.try(
        apply_move_members(
          registry,
          runtime.ledger(host),
          recorded.move_id,
          None,
          [],
        ),
      )
      use report <- result.try(
        session_workspace.report(runtime.ledger(host), recorded)
        |> result.map_error(refusal.unavailable),
      )
      let warnings = case report.superseded_count {
        0 -> warnings
        _ -> [
          sdk_http_api.reason(
            "workspace_superseded",
            int.to_string(report.superseded_count)
              <> " affected sessions were moved again or deleted",
          ),
          ..warnings
        ]
      }
      use capture <- result.try(
        session.capture(worker) |> result.map_error(refusal.failure),
      )
      Ok(#(
        capture,
        json.object([
          #("applied_count", json.int(report.applied_count)),
          #("deferred_count", json.int(report.deferred_count)),
          #("applied_ids", json.array(report.applied_ids, json.string)),
          #("deferred_ids", json.array(report.deferred_ids, json.string)),
          #("truncated", json.bool(report.truncated)),
          #(
            "warnings",
            json.array(list.take(warnings, 100), fn(value) { value }),
          ),
        ]),
      ))
    }
  }
}

fn apply_configuration_edit(
  worker: session.Session,
  version: session_configuration.Version,
  patch: session_configuration.Patch,
  attachment: Option(acp.Digest),
) -> Result(#(session.Capture, json.Json), sdk_http_api.Failure) {
  use _ <- result.try(case patch.prompts {
    Some(Some(value)) ->
      prompts.validate(value)
      |> result.map(fn(_) { Nil })
      |> result.map_error(fn(reason) {
        refusal.failure(refusal.Unavailable(reason))
      })
    _ -> Ok(Nil)
  })
  use _ <- result.try(
    validate_assistant_name(patch.assistant_name)
    |> result.map_error(refusal.failure),
  )
  session.change_configuration(worker, version, patch, attachment)
  |> result.map(fn(capture) { #(capture, json.null()) })
  |> result.map_error(refusal.failure)
}

fn apply_move_members(
  registry: Subject(Message),
  ledger: store.Store,
  move_id: String,
  after: Option(String),
  warnings: List(json.Json),
) -> Result(List(json.Json), sdk_http_api.Failure) {
  use members <- result.try(
    session_workspace.pending_members(ledger, move_id, after, 200)
    |> result.map_error(refusal.unavailable),
  )
  let warnings =
    list.fold(members, warnings, fn(warnings, id) {
      let applied = {
        use existing <- result.try(
          registry.existing(registry, id) |> result.map_error(refusal.explain),
        )
        case existing {
          None -> Ok(False)
          Some(existing) -> session.apply_workspace(existing)
        }
      }
      case applied {
        Error(reason) ->
          list.take(
            [sdk_http_api.reason("workspace_deferred", reason), ..warnings],
            100,
          )
        _ -> warnings
      }
    })
  case list.length(members) == 200 {
    False -> Ok(warnings)
    True ->
      apply_move_members(
        registry,
        ledger,
        move_id,
        list.last(members) |> option.from_result,
        warnings,
      )
  }
}

pub fn retitle(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.body(req, [], decode.success(Nil)))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session.generate_title(worker) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      json.object([#("message", json.string("Generating a session name."))]),
    ))
  }
  http_api.answer(outcome)
}
