//// Session input admission, preparation, hold/edit/cancel, and interrupt
//// HTTP handlers for `albedo/http/sessions/http_sessions`.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_session
import albedo/assembly/composition/capability_catalog
import albedo/http/configuration/http_wire
import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/platform/mesh/fence
import albedo/platform/refusal.{type Refusal}
import albedo/records/attachments/media_uploads
import albedo/records/attachments/pastes
import albedo/records/attachments/uploads
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/storage/submission
import albedo/records/transfer/moves
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/session
import albedo/session/registry.{type Config, type Message}
import albedo_clock
import albedo_sdk/command
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/location
import albedo_sdk/skills/catalog as skills
import albedo_sdk/skills/mentions
import albedo_sdk/storage
import albedo_sdk/store
import albedo_web/etag
import albedo_wire/common
import albedo_wire/sessions as wire
import albedo_wire_params as params
import gleam/bytes_tree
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

pub fn input(
  config: Config,
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use input <- result.try(http_api.input(req))
    let #(kind, client) = case input {
      http_api.MessageInput(client_id: client, ..) -> #(
        operations.Message,
        client,
      )
      http_api.ContinueInput(client) -> #(operations.Continue, client)
      http_api.SkillInput(_, _, _, client) -> #(operations.Skill, client)
      http_api.CommandInput(_, _, client) -> #(operations.Command, client)
      http_api.AcpPromptInput(_) -> #(operations.AcpPrompt, None)
    }
    let request =
      operations.Request(
        input_id,
        etag.strong(http_api.input_intent(input) |> json.to_string),
        kind,
        id,
        client,
      )
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    let ledger = runtime.ledger(host)
    use prior <- result.try(
      operations.check(ledger, request)
      |> result.map_error(fn(reason) {
        refusal.failure(case reason {
          refusal.IdConflict -> refusal.InputConflict
          _ -> reason
        })
      }),
    )
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_put_input_headers,
    ))
    use token <- result.try(http_api.optional_attachment_digest(
      headers.albedo_attachment_token,
    ))
    use _ <- result.try(case prior {
      // a lost-answer retry re-uploads clips the first send already took.
      Some(operations.Receipt(status: operations.Accepted, ..)) ->
        Ok(media_uploads.consume(
          config.home,
          id,
          http_api.upload_references(input),
        ))
      Some(_) -> Ok(Nil)
      None ->
        admit_new_input(
          config,
          registry,
          host,
          ledger,
          id,
          input_id,
          input,
          request,
          token,
        )
    })
    use result <- result.try(input_outcome(ledger, id, input_id))
    Ok(input_decision_response(result))
  }
  http_api.answer(outcome)
}

fn admit_new_input(
  config: Config,
  registry: Subject(Message),
  host: runtime.Runtime,
  ledger: store.Store,
  id: String,
  input_id: String,
  input: http_api.Input,
  request: operations.Request,
  token: Option(acp.Digest),
) -> Result(Nil, sdk_http_api.Failure) {
  use _ <- result.try(case moves.moved(ledger, id) {
    Ok(Some(record)) -> {
      let moved = moves.refusal(record)
      Error(refusal.failure(refusal.SessionMoved(moved.detail)))
    }
    Ok(None) -> Ok(Nil)
    Error(reason) -> Error(refusal.failure(refusal.StorageError(reason)))
  })
  use marker <- result.try(
    history.acp_marker(storage.host(ledger), id)
    |> result.map_error(refusal.unavailable),
  )
  use _ <- result.try(case marker, input {
    None, http_api.AcpPromptInput(..) | Some(_), _ ->
      http_acp.guard_input(marker, id, input, token)
    None, _ -> Ok(Nil)
  })
  let prepared = {
    use worker <- result.try(registry.lookup(registry, id))
    use prepared <- result.try(prepare_input(
      config,
      host,
      worker,
      input,
      id,
      input_id,
      input_id,
    ))
    case input, token {
      // The lease is checked again inside the session actor, at the
      // moment the input is taken.
      http_api.AcpPromptInput(..), Some(digest) ->
        session.admit_acp(worker, request, prepared, digest)
      http_api.MessageInput(observed_answer:, ..), _ ->
        session.admit_durable(worker, request, prepared, observed_answer)
      _, _ -> session.admit_durable(worker, request, prepared, None)
    }
  }
  case prepared {
    Ok(operations.Receipt(status: operations.Accepted, ..)) ->
      Ok(media_uploads.consume(
        config.home,
        id,
        http_api.upload_references(input),
      ))
    Ok(_) -> Ok(Nil)
    Error(reason) -> {
      let failure = refusal.failure(reason)
      case failure.status >= 500 {
        True -> Error(failure)
        False ->
          operations.reject(
            ledger,
            request,
            operations.Rejection(failure.status, failure.code, failure.detail),
          )
          |> result.replace(Nil)
          |> result.map_error(refusal.failure)
      }
    }
  }
}

/// The submission `input` makes. Pasted text and attached files are saved
/// under `files_key`: the input's id, or a fresh key for an edit, so an edit
/// never rewrites a file the version already read points to.
fn prepare_input(
  config: Config,
  host: runtime.Runtime,
  worker: session.Session,
  input: http_api.Input,
  session_id: String,
  input_id: String,
  files_key: String,
) -> Result(submission.Submission, Refusal) {
  // Commands can run extension code and file expansion writes into the home
  // before durable admission. Only plain messages take the protected path.
  use _ <- result.try(case input {
    http_api.MessageInput(_, [], [], [], _, _) -> Ok(Nil)
    _ -> fence.local(config.home, session_id)
  })
  let client = case input {
    http_api.MessageInput(client_id: client, ..)
    | http_api.ContinueInput(client)
    | http_api.SkillInput(_, _, _, client)
    | http_api.CommandInput(_, _, client) -> option.unwrap(client, "")
    http_api.AcpPromptInput(_) -> ""
  }
  case input {
    http_api.MessageInput(text, uploaded, pasted, files, _, _) ->
      prepare_message(
        config,
        worker,
        text,
        uploaded,
        pasted,
        files,
        client,
        session_id,
        input_id,
        files_key,
      )
    http_api.ContinueInput(_) -> Ok(session.continuation(client, input_id))
    http_api.AcpPromptInput(blocks) ->
      prepare_acp_prompt(worker, blocks, client, input_id)
    http_api.SkillInput(candidate_id, revision, arguments, _) ->
      prepare_skill(
        config,
        host,
        worker,
        candidate_id,
        revision,
        arguments,
        client,
        input_id,
      )
    http_api.CommandInput(command_id, supplied, _) -> {
      use #(commands, context) <- result.try(
        session.commands(worker) |> refusal.storage,
      )
      use selected <- result.try(
        list.find(commands, fn(command) { command.name == command_id })
        |> result.replace_error(refusal.Unavailable("unknown input command")),
      )
      use arguments <- result.try(
        decode.run(supplied, decode.dict(decode.string, decode.string))
        |> result.replace_error(refusal.Unavailable(
          "command arguments must be declared strings",
        )),
      )
      use #(display, text, skill) <- result.try(
        command.prepare_input(selected, context, arguments) |> refusal.storage,
      )
      Ok(submission.Submission(
        display,
        text,
        client,
        submission.Chat,
        [],
        Some(input_id),
        Some(input_id),
        None,
        [],
        skill,
      ))
    }
  }
}

fn prepare_message(
  config: Config,
  worker: session.Session,
  text: String,
  uploaded: List(http_api.ImageUpload),
  pasted: List(String),
  files: List(uploads.Upload),
  client: String,
  session_id: String,
  input_id: String,
  files_key: String,
) -> Result(submission.Submission, Refusal) {
  use images <- result.try(
    list.try_map(uploaded, fn(uploaded) {
      case uploaded {
        http_api.ImageUpload(mime_type, data) ->
          media_uploads.media(mime_type, data)
        http_api.UploadReference(upload) ->
          media_uploads.read(
            config.home,
            session_id,
            upload,
            albedo_clock.system_seconds(),
          )
      }
    }),
  )
  use _ <- result.try(
    case string.trim(text) != "" || images != [] || files != [] {
      True -> Ok(Nil)
      False -> Error(refusal.MessageEmpty)
    },
  )
  // Refuse files before saving any paste. The session checks the
  // workspace again when it admits the input.
  use checked <- result.try(case files {
    [] -> Ok([])
    _ -> {
      use capture <- result.try(session.capture(worker))
      use workspace <- result.try(
        location.parse(capture.info.cwd) |> refusal.storage,
      )
      uploads.check(files, workspace)
    }
  })
  use expanded <- result.try(
    pastes.expand(text, pasted, config.home, session_id, files_key)
    |> refusal.storage,
  )
  use expanded <- result.try(
    expand_skill_mentions(worker, mentions.names(text), expanded)
    |> refusal.storage,
  )
  use #(expanded, attached) <- result.try(
    uploads.expand(expanded, checked, config.home, session_id, files_key)
    |> refusal.storage,
  )
  Ok(submission.Submission(
    text,
    expanded,
    client,
    submission.Chat,
    images,
    Some(input_id),
    Some(input_id),
    Some(text),
    attached,
    None,
  ))
}

fn prepare_acp_prompt(
  worker: session.Session,
  blocks: List(acp.Block),
  client: String,
  input_id: String,
) -> Result(submission.Submission, Refusal) {
  use images <- result.try(
    acp.images(blocks) |> result.replace_error(refusal.ImageInvalid),
  )
  let display = acp.render_display(blocks)
  let model_text = acp.render_model(blocks)
  let user_text =
    blocks
    |> list.filter_map(fn(block) {
      case block {
        acp.TextBlock(text:, ..) -> Ok(text)
        _ -> Error(Nil)
      }
    })
    |> string.join("\n")
  use activation <- result.try(
    acp_skill_activation(worker, blocks, model_text)
    |> refusal.storage,
  )
  use expanded <- result.try(
    case activation {
      Some(skill) -> Ok(skills.activation_prompt(skill))
      None ->
        expand_skill_mentions(worker, mentions.names(user_text), model_text)
    }
    |> refusal.storage,
  )
  Ok(submission.Submission(
    display,
    expanded,
    client,
    submission.Acp,
    images,
    Some(input_id),
    Some(input_id),
    Some(user_text),
    [],
    option.map(activation, skills.activation_loaded),
  ))
}

fn prepare_skill(
  config: Config,
  host: runtime.Runtime,
  worker: session.Session,
  candidate_id: String,
  revision: String,
  arguments: String,
  client: String,
  input_id: String,
) -> Result(submission.Submission, Refusal) {
  use capture <- result.try(session.capture(worker))
  use snapshot <- result.try(
    session_catalog.inspect(
      config.home,
      runtime.inventory(host),
      capture.info.id,
    )
    |> result.map_error(session_catalog.refuse),
  )
  use _ <- result.try(case snapshot.revision == revision {
    True -> Ok(Nil)
    False -> Error(refusal.CatalogChanged)
  })
  use selected <- result.try(
    list.find(snapshot.candidates, fn(candidate) {
      candidate.id == candidate_id
      && candidate.kind == capability_catalog.Skill
      && candidate.valid
      && candidate.eligible
      && candidate.shadowed_by == None
    })
    |> result.replace_error(refusal.Unavailable("skill is not eligible")),
  )
  use name <- result.try(option.to_result(
    selected.preference_key,
    refusal.Unavailable("skill has no identity"),
  ))
  use #(commands, context) <- result.try(
    session.commands(worker) |> refusal.storage,
  )
  use command <- result.try(
    list.find(commands, fn(command) { command.name == "/" <> name })
    |> result.replace_error(refusal.Unavailable("skill is not loaded")),
  )
  use activate <- result.try(option.to_result(
    command.skill_activation,
    refusal.Unavailable("skill is not a turn input"),
  ))
  use activation <- result.try(activate(context, arguments) |> refusal.storage)
  Ok(submission.Submission(
    skills.activation_display(activation),
    skills.activation_prompt(activation),
    client,
    submission.Chat,
    [],
    Some(input_id),
    Some(input_id),
    Some(skills.activation_display(activation)),
    [],
    Some(skills.activation_loaded(activation)),
  ))
}

/// The message with each available skill it mentions, activated once in
/// mention order. Names that are not skills stay literal text.
fn expand_skill_mentions(
  worker: session.Session,
  names: List(String),
  text: String,
) -> Result(String, String) {
  case names {
    [] -> Ok(text)
    _ -> {
      use #(commands, context) <- result.try(session.commands(worker))
      let activators =
        list.filter_map(names, fn(name) {
          let wanted = skills.command_name(name)
          use item <- result.try(
            list.find(commands, fn(item) { item.name == wanted }),
          )
          option.to_result(item.skill_activation, Nil)
        })
      use activations <- result.try(
        list.try_map(activators, fn(activate) { activate(context, "") }),
      )
      Ok(skills.mention_prompt(text, activations))
    }
  }
}

/// Only a leading editor text block can invoke a slash command. Rendered
/// context following the command remains part of its arguments.
fn acp_skill_activation(
  worker: session.Session,
  blocks: List(acp.Block),
  model_text: String,
) -> Result(Option(skills.Activation), String) {
  case blocks {
    [acp.TextBlock(text: "/" <> _, ..), ..] -> {
      use #(commands, context) <- result.try(session.commands(worker))
      case match_skill_activation(commands, model_text) {
        Ok(#(activate, arguments)) ->
          activate(context, arguments) |> result.map(Some)
        Error(Nil) -> Ok(None)
      }
    }
    _ -> Ok(None)
  }
}

fn match_skill_activation(
  commands: List(command.Command(command.Context)),
  model_text: String,
) -> Result(
  #(fn(command.Context, String) -> Result(skills.Activation, String), String),
  Nil,
) {
  list.find_map(commands, fn(item) {
    use activate <- result.try(option.to_result(item.skill_activation, Nil))
    let rest = string.remove_prefix(model_text, item.name)
    let arguments = string.trim_start(rest)
    case rest != model_text && { rest == "" || arguments != rest } {
      True -> Ok(#(activate, arguments))
      False -> Error(Nil)
    }
  })
}

fn input_outcome(
  ledger: store.Store,
  session_id: String,
  id: String,
) -> Result(operations.InputOutcome, sdk_http_api.Failure) {
  use known <- result.try(
    operations.input_outcome(ledger, id)
    |> result.map_error(refusal.unavailable),
  )
  case known {
    Some(outcome)
      if outcome.receipt.operation.target == session_id
      && outcome.receipt.operation.kind != operations.Create
    -> Ok(outcome)
    Some(_) -> Error(refusal.failure(refusal.InputResourceConflict))
    None -> {
      use _ <- result.try(
        operations.validate_id(id, albedo_clock.system_ms())
        |> result.map_error(refusal.failure),
      )
      Error(refusal.failure(refusal.InputUnknown))
    }
  }
}

fn input_decision_response(
  outcome: operations.InputOutcome,
) -> response.Response(mist.ResponseData) {
  case outcome.receipt.status {
    operations.Accepted ->
      sdk_http_api.reply(outcome.receipt.http_status, http_wire.input(outcome))
    operations.Rejected ->
      sdk_http_api.problem(
        outcome.receipt.http_status,
        rejection_failure(outcome.receipt),
        Some(
          common.ProblemDecisionInput(
            common.InputDecision(http_wire.input(outcome)),
          ),
        ),
      )
  }
}

pub fn rejection_failure(receipt: operations.Receipt) -> sdk_http_api.Failure {
  case receipt.rejection {
    Some(reason) ->
      refusal.failure(refusal.RetainedRejection(
        reason.status,
        reason.code,
        reason.detail,
      ))
    None -> refusal.failure(refusal.RejectionUnavailable(receipt.http_status))
  }
}

pub fn input_read(
  registry: Subject(Message),
  id: String,
  input_id: String,
  _req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use input <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(200, http_wire.input(input)))
  }
  http_api.answer(outcome)
}

pub fn cancel(
  registry: Subject(Message),
  id: String,
  input_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use headers <- result.try(sdk_http_api.decode_headers(
      req,
      params.decode_cancel_input_headers,
    ))
    use token <- result.try(http_api.optional_attachment_digest(
      headers.albedo_attachment_token,
    ))
    use known <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    let terminal =
      known.receipt.status == operations.Rejected
      || known.receipt.delivery == Some(operations.Cancelled)
      || case known.turn {
        Some(turn) -> turn.ended_at != None
        None -> False
      }
    use cancelled <- result.try(case terminal {
      True -> {
        use _ <- result.try(
          acp_session.authorize_cancellation(runtime.ledger(host), id, token)
          |> result.map_error(refusal.failure),
        )
        Ok(session.NotPending)
      }
      False -> {
        use worker <- result.try(
          registry.lookup(registry, id)
          |> result.map_error(refusal.failure),
        )
        session.cancel_input(worker, input_id, token)
        |> result.map_error(refusal.failure)
      }
    })
    let cancellation = case cancelled {
      session.Cancelled -> wire.InputCancellationResultCancelled
      session.InterruptRequested ->
        wire.InputCancellationResultInterruptRequested
      session.SharedRunning -> wire.InputCancellationResultSharedRunning
      session.NotPending -> wire.InputCancellationResultNotPending
    }
    use input <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(
      200,
      wire.encode_input_cancellation(wire.InputCancellation(
        input: http_wire.input(input),
        result: cancellation,
      )),
    ))
  }
  http_api.answer(outcome)
}

/// `POST /sessions/{id}/inputs/{input_id}/hold`: hold a person's waiting
/// message while they edit it, or renew the hold. Nothing queued from it on is
/// read until the edit is saved or released, or the lease runs out unrenewed.
pub fn hold(
  registry: Subject(Message),
  id: String,
  input_id: String,
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use worker <- result.try(waiting_input(registry, id, input_id))
    use _ <- result.try(
      session.hold_input(worker, input_id) |> result.map_error(refusal.failure),
    )
    Ok(sdk_http_api.reply(
      200,
      wire.encode_input_hold(wire.InputHold(lease_ms: session.hold_ms)),
    ))
  }
  http_api.answer(outcome)
}

/// `DELETE /sessions/{id}/inputs/{input_id}/hold`: the message is read as it
/// is, in its place in the queue.
pub fn release(
  registry: Subject(Message),
  id: String,
  input_id: String,
  _req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use worker <- result.try(waiting_input(registry, id, input_id))
    use _ <- result.try(
      session.release_input(worker, input_id)
      |> result.map_error(refusal.unavailable),
    )
    Ok(response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new())))
  }
  http_api.answer(outcome)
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
  let outcome = {
    use input <- result.try(http_api.input(req))
    use _ <- result.try(case input {
      http_api.MessageInput(observed_answer: None, ..) -> Ok(Nil)
      _ -> Error(refusal.failure(refusal.InputNotEditable))
    })
    use worker <- result.try(waiting_input(registry, id, input_id))
    use host <- result.try(
      registry.host(registry) |> result.map_error(refusal.failure),
    )
    use submission <- result.try(
      prepare_input(
        config,
        host,
        worker,
        input,
        id,
        input_id,
        input_id <> "-" <> mail.new_id(),
      )
      |> result.map_error(refusal.failure),
    )
    use _ <- result.try(
      session.edit_input(worker, submission)
      |> result.map_error(refusal.failure),
    )
    media_uploads.consume(config.home, id, http_api.upload_references(input))
    use edited <- result.try(input_outcome(runtime.ledger(host), id, input_id))
    Ok(sdk_http_api.reply(
      200,
      wire.encode_input_edit(wire.InputEdit(http_wire.input(edited))),
    ))
  }
  http_api.answer(outcome)
}

/// The session holding `input_id`, an input it accepted; whether the input
/// still waits is the session's to say.
fn waiting_input(
  registry: Subject(Message),
  id: String,
  input_id: String,
) -> Result(session.Session, sdk_http_api.Failure) {
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  use _ <- result.try(input_outcome(runtime.ledger(host), id, input_id))
  registry.lookup(registry, id) |> result.map_error(refusal.failure)
}

pub fn interrupt(
  registry: Subject(Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use captured <- result.try(http_api.interrupt(req))
    use worker <- result.try(
      registry.lookup(registry, id)
      |> result.map_error(refusal.failure),
    )
    use result <- result.try(
      session.interrupt_captured(worker, case captured {
        http_api.Observed(run_id, through) -> Some(#(run_id, through))
        http_api.Current -> None
      })
      |> result.map_error(refusal.unavailable),
    )
    Ok(sdk_http_api.reply(
      200,
      wire.encode_interruption(
        wire.Interruption(
          run_id: result.run_id,
          state: case result.requested {
            True -> wire.InterruptionStateRequested
            False -> wire.InterruptionStateAlreadyEnded
          },
          cancelled_input_ids: result.cancelled_input_ids,
          warnings: [],
        ),
      ),
    ))
  }
  http_api.answer(outcome)
}
