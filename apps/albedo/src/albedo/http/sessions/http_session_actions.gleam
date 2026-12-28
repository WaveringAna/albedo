//// Session configuration patching, workspace moves, lifecycle actions, and
//// operational HTTP handlers for `albedo/http/sessions/http_sessions`.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_attachments
import albedo/http/configuration/http_configuration
import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/observation/events
import albedo/platform/bus/bus
import albedo/platform/refusal.{type Refusal}
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_configuration
import albedo/records/storage/sessions/session_lookup
import albedo/records/storage/sessions/session_workspace
import albedo/runtime
import albedo/session
import albedo/session/registry.{type Config, type Message, SessionDeleted}
import albedo/session/registry/session_deletion
import albedo/session/turns/compaction_action
import albedo_clock
import albedo_sdk/cache_ttl
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/prompts
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire/common
import albedo_wire/sessions as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/http.{Get, Patch}
import gleam/http/request
import gleam/http/response
import gleam/int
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
    use _ <- result.try(sdk_http_api.empty_body(req))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use visit <- result.try(
      session_configuration.visit(runtime.ledger(host), id, visit_id)
      |> result.map_error(refusal.failure),
    )
    case visit.1 {
      True ->
        bus.invalidate(
          [router.path(router.ListSessions), router.path(router.GetSession(id))],
          [id],
          True,
        )
      False -> Nil
    }
    Ok(sdk_http_api.reply(
      200,
      wire.encode_visit(wire.Visit(
        visit_id: visit.0.visit_id,
        session_id: visit.0.session_id,
        opens: visit.0.opens,
      )),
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
    use change <- result.try(http_configuration.change(req))
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_patch_session_headers,
    ))
    use token <- result.try(http_api.optional_attachment_digest(
      headers.albedo_attachment_token,
    ))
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
    use _ <- result.try(sdk_http_api.check_match(
      headers.if_match,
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
    let resource = http_configuration.resource(changed.0.configuration)
    let composition = changed.0.composition
    let response =
      wire.SessionConfigurationChange(
        resource:,
        application: wire.ConfigurationApplication(
          desired_revision: composition.desired_revision,
          loaded_revision: composition.loaded_revision,
          needs_reload: composition.needs_reload,
        ),
        pending_switch: Some(http_configuration.pending(
          changed.0.pending_switch,
          id,
        )),
        move: option.map(changed.1, Some),
      )
    Ok(
      sdk_http_api.reply(
        200,
        wire.encode_session_configuration_change(response),
      )
      |> response.set_header("etag", resource.etag),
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
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    case req.method {
      Patch -> {
        // Fast mode changes how turns run and what they cost, so an ACP
        // session's editor owns it, as it owns the model.
        use _ <- result.try(http_acp.guard_unless_holder(registry, id, req))
        use body <- result.try(sdk_http_api.schema_body(
          req,
          wire.patch_fast_mode_request_application_merge_patch_json_decoder(),
        ))
        use host <- result.try(
          registry.host(registry) |> result.map_error(refusal.failure),
        )
        use observed <- result.try(
          conversation.capture(runtime.ledger(host), id)
          |> result.map_error(refusal.failure),
        )
        use headers <- result.try(sdk_http_api.decode_headers(
          req,
          params.decode_patch_fast_mode_headers,
        ))
        use _ <- result.try(sdk_http_api.check_match(
          headers.if_match,
          http_configuration.etag(observed.configuration),
        ))
        // Invert the configuration protected by If-Match, not a client-side
        // snapshot. The session owner checks this version again before saving.
        let enabled = case body.state {
          wire.PatchFastModeRequestApplicationMergePatchJsonStateOn -> True
          wire.PatchFastModeRequestApplicationMergePatchJsonStateOff -> False
          wire.PatchFastModeRequestApplicationMergePatchJsonStateToggle ->
            !observed.configuration.fast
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
              ..session_configuration.no_edits,
              fast: Some(enabled),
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
    use query <- result.try(sdk_http_api.decode_query_request(
      req,
      params.decode_delete_session_query,
    ))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use observed <- result.try(
      conversation.capture(runtime.ledger(host), id)
      |> result.map_error(refusal.failure),
    )
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_delete_session_headers,
    ))
    use _ <- result.try(sdk_http_api.check_match(
      headers.if_match,
      http_configuration.etag(observed.configuration),
    ))
    use _ <- result.try(case query.scope, query.family_revision {
      "subtree", None ->
        Error(sdk_http_api.invalid("subtree deletion requires family_revision"))
      _, Some(revision) ->
        case
          revision == http_configuration.family_revision(observed.configuration)
        {
          True -> Ok(Nil)
          False -> Error(refusal.failure(refusal.FamilyChanged))
        }
      _, _ -> Ok(Nil)
    })
    use deleted <- result.try(
      session_deletion.execute(
        host,
        config.home,
        family.DeletionRequest(
          id,
          observed.configuration.revision,
          observed.family.revision,
          query.scope == "subtree",
        ),
        fn(deleted) { process.send(registry, SessionDeleted(deleted)) },
      )
      |> result.map_error(refusal.failure),
    )
    list.each(deleted.deleted_ids, acp_attachments.forget)
    Ok(sdk_http_api.reply(
      200,
      wire.encode_session_deletion(wire.SessionDeletion(
        state: case deleted.remaining_count {
          0 -> wire.SessionDeletionStateComplete
          _ -> wire.SessionDeletionStatePartial
        },
        deleted_count: deleted.deleted_count,
        remaining_count: deleted.remaining_count,
        deleted_ids: deleted.deleted_ids,
        remaining: list.map(deleted.remaining, fn(item) {
          wire.SessionDeletionRemainingItem(
            id: item.0,
            reason: events.reason("deletion_failed", item.1),
          )
        }),
        truncated: deleted.truncated,
      )),
    ))
  }
  http_api.answer(outcome)
}

/// The window a session compacts against: its own, else its model's.
pub fn media(
  registry: Subject(Message),
  id: String,
  _req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer(shaken(registry, id, []))
}

pub fn shake(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_acp.guard(registry, id))
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.shake_request_decoder(),
    ))
    use _ <- result.try(http_api.require_nonblank([body.media]))
    shaken(
      registry,
      id,
      body.media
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
    use _ <- result.try(http_acp.guard(registry, id))
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.rewind_request_decoder(),
    ))
    use _ <- result.try(http_api.require_nonblank([body.checkpoint_id]))
    let wanted = option.flatten(body.summary)
    use checkpoint <- result.try(
      int.parse(body.checkpoint_id)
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
      Some(requested) ->
        session.summarize_tail(
          worker,
          checkpoint,
          option.flatten(requested.instructions),
        )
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
      wire.encode_rewind_result(wire.RewindResult(
        archive_session_id: rewound.archive_id,
        input: rewound.input,
        summary: option.map(summary, fn(done) { done.0 }),
      )),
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
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.schema_body(
      req,
      common.empty_request_decoder(),
    ))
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
      wire.encode_kernel_upgrade_result(wire.KernelUpgradeResult(
        old_build: option.then(report.old, fn(value) { value.build }),
        new_build: option.then(report.new, fn(value) { value.build }),
        state: report.state,
        old_kernel_id: option.map(report.old, fn(value) { value.instance_id }),
        new_kernel_id: option.map(report.new, fn(value) { value.instance_id }),
        stopped_jobs: list.map(report.stopped_jobs, fn(id) {
          wire.KernelUpgradeResultStoppedJobsItem(
            id:,
            reason: events.reason(
              "kernel_upgrade",
              "the previous kernel was stopped during upgrade",
            ),
          )
        }),
        warnings: list.map(list.take(report.warnings, 200), events.reason(
          "kernel_upgrade_warning",
          _,
        )),
        failure: option.map(report.failure, events.reason(
          "kernel_upgrade_failed",
          _,
        )),
      )),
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
    use _ <- result.try(http_acp.guard(registry, id))
    use _ <- result.try(sdk_http_api.schema_body(
      req,
      common.empty_request_decoder(),
    ))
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
    use _ <- result.try(case req.method {
      http.Get ->
        sdk_http_api.decode_headers(req, params.decode_get_compaction_headers)
        |> result.replace(Nil)
      _ ->
        sdk_http_api.decode_headers(req, params.decode_put_compaction_headers)
        |> result.replace(Nil)
    })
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
        operations.validate_id(action_id, albedo_clock.system_ms())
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
  use body <- result.try(sdk_http_api.schema_body(
    req,
    wire.compaction_request_decoder(),
  ))
  let strategy = body.strategy
  use _ <- result.try(http_api.require_nonblank(option.values([strategy])))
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
    use _ <- result.try(http_acp.guard(registry, id))
    use body <- result.try(sdk_http_api.schema_body(
      req,
      wire.reload_request_decoder(),
    ))
    let target = option.unwrap(body.target, wire.ReloadRequestTargetBoth)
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
  target: wire.ReloadRequestTarget,
) -> Result(response.Response(mist.ResponseData), sdk_http_api.Failure) {
  use session_result <- result.try(case target {
    wire.ReloadRequestTargetModels -> Ok(None)
    _ -> reload_session_part(registry, host, id) |> result.map(Some)
  })
  use models <- result.try(case target {
    wire.ReloadRequestTargetSession -> Ok([])
    _ ->
      runtime.reload_catalogs(host, id)
      |> result.map_error(refusal.unavailable)
  })
  let cache_policy = case target {
    wire.ReloadRequestTargetSession -> None
    _ -> Some(reload_cache_policy())
  }
  Ok(sdk_http_api.reply(
    200,
    wire.encode_reload_result(wire.ReloadResult(
      session: session_result,
      cache_policy:,
      models: list.map(list.take(models, 200), model_reload),
    )),
  ))
}

fn reload_session_part(
  registry: Subject(Message),
  host: runtime.Runtime,
  id: String,
) -> Result(wire.SessionReloadOutcome, sdk_http_api.Failure) {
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
  let #(state, failure) = case changed {
    Ok(_) -> #(wire.SessionReloadOutcomeStateApplied, None)
    Error(reason) -> #(
      wire.SessionReloadOutcomeStateFailed,
      Some(events.reason("session_reload_failed", reason)),
    )
  }
  Ok(wire.SessionReloadOutcome(
    state:,
    loaded_revision:,
    restart_required: option.map(kernel, fn(kernel) { kernel.stale != None })
      |> option.unwrap(False),
    warnings: list.map(list.take(warnings, 100), events.reason(
      "reload_warning",
      _,
    )),
    failure:,
  ))
}

fn reload_cache_policy() -> wire.CachePolicyReloadOutcome {
  case cache_ttl.reload() {
    Ok(_) ->
      wire.CachePolicyReloadOutcome(
        wire.CachePolicyReloadOutcomeStateRefreshed,
        None,
      )
    Error(reason) ->
      wire.CachePolicyReloadOutcome(
        wire.CachePolicyReloadOutcomeStateFailed,
        Some(events.reason("cache_policy_reload_failed", reason)),
      )
  }
}

fn model_reload(
  model: #(String, Result(Nil, String)),
) -> wire.ModelReloadOutcome {
  case model.1 {
    Ok(_) ->
      wire.ModelReloadOutcome(
        provider: model.0,
        state: wire.ModelReloadOutcomeStateRefreshed,
        observed_at: Some(albedo_clock.format_rfc3339(albedo_clock.system_ms())),
        failure: None,
      )
    Error(reason) ->
      wire.ModelReloadOutcome(
        provider: model.0,
        state: wire.ModelReloadOutcomeStateFailed,
        observed_at: None,
        failure: Some(events.reason("model_reload_failed", reason)),
      )
  }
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
) -> Result(
  #(session.Capture, Option(wire.SessionConfigurationChangeMove)),
  sdk_http_api.Failure,
) {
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
          events.reason(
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
        Some(wire.SessionConfigurationChangeMove(
          applied_count: report.applied_count,
          deferred_count: report.deferred_count,
          applied_ids: report.applied_ids,
          deferred_ids: report.deferred_ids,
          truncated: report.truncated,
          warnings: list.take(warnings, 100),
        )),
      ))
    }
  }
}

fn apply_configuration_edit(
  worker: session.Session,
  version: session_configuration.Version,
  patch: session_configuration.Patch,
  attachment: Option(acp.Digest),
) -> Result(
  #(session.Capture, Option(wire.SessionConfigurationChangeMove)),
  sdk_http_api.Failure,
) {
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
  |> result.map(fn(capture) { #(capture, None) })
  |> result.map_error(refusal.failure)
}

fn apply_move_members(
  registry: Subject(Message),
  ledger: store.Store,
  move_id: String,
  after: Option(String),
  warnings: List(common.SafeReason),
) -> Result(List(common.SafeReason), sdk_http_api.Failure) {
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
            [events.reason("workspace_deferred", reason), ..warnings],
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
    use _ <- result.try(sdk_http_api.schema_body(
      req,
      wire.generate_session_title_request_decoder(),
    ))
    use worker <- result.try(
      registry.lookup(registry, id) |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session.generate_title(worker) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      wire.encode_generate_session_title_response200(
        wire.GenerateSessionTitleResponse200(
          message: "Generating a session name.",
          extra_properties: dict.new(),
        ),
      ),
    ))
  }
  http_api.answer(outcome)
}
