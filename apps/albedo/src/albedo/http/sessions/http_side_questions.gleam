//// Human-only side inference resources; these routes never submit a turn.

import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/platform/refusal
import albedo/records/side_question
import albedo/records/storage/operations
import albedo/records/storage/sessions/session_lookup
import albedo/runtime
import albedo/session
import albedo/session/registry
import albedo/session/turns/session_side_question
import albedo_clock
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/option.{None, Some}
import gleam/result
import mist

pub fn failure(reason: side_question.Refusal) -> sdk_http_api.Failure {
  refusal.failure(case reason {
    side_question.Invalid -> refusal.SideQuestionInvalid
    side_question.Conflict -> refusal.SideQuestionConflict
    side_question.Busy -> refusal.SideQuestionBusy
    side_question.NoContext(detail) -> refusal.SideQuestionNoContext(detail)
    side_question.NotFound -> refusal.SideQuestionNotFound
    side_question.Unanswered -> refusal.SideQuestionUnanswered
    side_question.ContinuingElsewhere -> refusal.SideQuestionContinuing
    side_question.ContinuedElsewhere(_) -> refusal.SideQuestionContinued
    side_question.Unavailable -> refusal.SideQuestionUnavailable
  })
}

fn envelope(
  exchange: side_question.Exchange,
) -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    200,
    json.object([#("side_question", side_question.encode(exchange))]),
  )
}

fn loaded(
  registry: Subject(registry.Message),
  id: String,
) -> Result(session.Session, sdk_http_api.Failure) {
  use host <- result.try(
    registry.host(registry) |> result.map_error(refusal.failure),
  )
  let ledger = runtime.ledger(host)
  use _ <- result.try(
    session_lookup.info(storage.host(ledger), id)
    |> result.map_error(refusal.failure),
  )
  use worker <- result.try(loaded_actor(registry, id))
  case worker {
    Some(worker) -> Ok(worker)
    None -> {
      use boundary <- result.try(
        history.snapshot(storage.host(ledger), id)
        |> result.map_error(refusal.unavailable),
      )
      case boundary.upper > 0 {
        True ->
          registry.lookup(registry, id) |> result.map_error(refusal.failure)
        False ->
          Error(
            failure(side_question.NoContext(
              "send a message first to prepare conversation context",
            )),
          )
      }
    }
  }
}

fn loaded_actor(
  registry: Subject(registry.Message),
  id: String,
) -> Result(option.Option(session.Session), sdk_http_api.Failure) {
  use _ <- result.try(http_acp.guard(registry, id))
  registry.existing(registry, id) |> result.map_error(refusal.failure)
}

pub fn put(
  registry: Subject(registry.Message),
  id: String,
  question_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    use question <- result.try(sdk_http_api.body(
      req,
      ["question"],
      decode.field("question", decode.string, decode.success),
    ))
    use _ <- result.try(
      operations.validate_id(question_id, albedo_clock.system_ms())
      |> result.map_error(refusal.failure),
    )
    use worker <- result.try(loaded(registry, id))
    session.ask_side_question(worker, question_id, question)
    |> result.map(envelope)
    |> result.map_error(failure)
  })
}

fn existing_worker(
  registry: Subject(registry.Message),
  id: String,
) -> Result(session.Session, sdk_http_api.Failure) {
  use current <- result.try(loaded_actor(registry, id))
  case current {
    Some(worker) -> Ok(worker)
    None -> {
      use host <- result.try(
        registry.host(registry) |> result.map_error(refusal.failure),
      )
      use exists <- result.try(
        session_side_question.has(runtime.ledger(host), id)
        |> result.map_error(refusal.unavailable),
      )
      case exists {
        True ->
          registry.lookup(registry, id) |> result.map_error(refusal.failure)
        False -> Error(failure(side_question.NotFound))
      }
    }
  }
}

pub fn patch(
  registry: Subject(registry.Message),
  id: String,
  question_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    use dismissed <- result.try(sdk_http_api.body(
      req,
      ["dismissed"],
      decode.field("dismissed", decode.bool, decode.success),
    ))
    use worker <- result.try(existing_worker(registry, id))
    session.dismiss_side_question(worker, question_id, dismissed)
    |> result.map(envelope)
    |> result.map_error(failure)
  })
}

pub fn cancel(
  registry: Subject(registry.Message),
  id: String,
  question_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.answer({
    use _ <- result.try(http_api.json_parameters(req, []))
    use _ <- result.try(sdk_http_api.empty_body(req))
    use worker <- result.try(existing_worker(registry, id))
    session.cancel_side_question(worker, question_id)
    |> result.map(envelope)
    |> result.map_error(failure)
  })
}
