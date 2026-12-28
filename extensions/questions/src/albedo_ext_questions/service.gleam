//// HTTP endpoints and session sidebar glance for `/extensions/questions`.

import albedo_ext_questions/starting
import albedo_questions/ledger
import albedo_questions/types
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import albedo_wire/questions as wire
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import mist

fn failure(error: ledger.Error) -> api.Failure {
  case error {
    ledger.Invalid(detail) -> api.invalid(detail)
    ledger.NotFound -> api.Failure(404, "not_found", "question set not found")
    ledger.Forbidden(detail) -> api.Failure(403, "forbidden", detail)
    ledger.Conflict(detail) -> api.Failure(409, "conflict", detail)
    ledger.Full ->
      api.Failure(409, "limit_reached", "too many open question sets")
    ledger.Storage(detail) -> api.Failure(503, "storage_failed", detail)
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let selected = api.route("questions", req.method, path)
  use query <- result.try(case selected {
    Ok(route) -> api.route_query(req, route)
    Error(_) -> api.parameters(req, [])
  })
  case selected {
    Ok(router.ListSessionQuestions(session_id)) -> {
      use filter <- result.try(api.decode_query_fields(
        query,
        params.decode_list_session_questions_query,
      ))
      let read = case filter.status {
        option.Some("all") -> ledger.list_all_user_sets
        _ -> ledger.list_open_user_sets
      }
      use sets <- result.try(
        read(daemon.storage, session_id) |> result.map_error(failure),
      )
      Ok(api.reply(
        200,
        wire.encode_question_set_list(
          wire.QuestionSetList(list.map(sets, types.wire_set)),
        ),
      ))
    }
    Ok(router.GetQuestionSet(set_id)) -> {
      use set <- result.try(
        ledger.get(daemon.storage, set_id) |> result.map_error(failure),
      )
      Ok(api.reply(200, types.set_to_json(set)))
    }
    Ok(router.AnswerQuestionSet(set_id)) -> {
      use body <- result.try(api.schema_body(
        req,
        wire.question_answer_request_decoder(),
      ))
      use existing <- result.try(
        ledger.get(daemon.storage, set_id) |> result.map_error(failure),
      )
      use normalized <- result.try(
        types.normalize_answer_fields(existing.questions, body.answers)
        |> result.map_error(api.invalid),
      )
      use settled <- result.try(
        ledger.answer(
          daemon.storage,
          daemon.inbox,
          set_id,
          None,
          option.unwrap(body.revision, 0),
          normalized,
          option.unwrap(body.via, ""),
        )
        |> result.map_error(failure),
      )
      notify(daemon, settled.session)
      Ok(api.reply(200, types.set_to_json(settled)))
    }
    Ok(router.StartSuggestion(set_id)) -> {
      use body <- result.try(api.schema_body(
        req,
        wire.suggestion_start_request_decoder(),
      ))
      use via <- result.try(
        types.validate_via(option.unwrap(body.via, ""))
        |> result.map_error(api.invalid),
      )
      use #(claimed, item, start) <- result.try(
        ledger.claim_start(
          daemon.storage,
          set_id,
          body.suggestion,
          option.unwrap(body.note, ""),
        )
        |> result.map_error(failure),
      )
      notify(daemon, claimed.session)
      let outcome = starting.run(daemon, claimed.session, item.label, start)
      use finished <- result.try(
        ledger.finish_start(
          daemon.storage,
          daemon.inbox,
          set_id,
          body.suggestion,
          outcome,
          via,
        )
        |> result.map_error(failure),
      )
      notify(daemon, finished.session)
      Ok(api.reply(200, types.set_to_json(finished)))
    }
    Ok(router.ReplyToSuggestion(set_id)) -> {
      use body <- result.try(api.schema_body(
        req,
        wire.suggestion_reply_request_decoder(),
      ))
      use replied <- result.try(
        ledger.reply(
          daemon.storage,
          daemon.inbox,
          set_id,
          body.suggestion,
          option.unwrap(body.decline, False),
          option.unwrap(body.note, ""),
          option.unwrap(body.via, ""),
        )
        |> result.map_error(failure),
      )
      notify(daemon, replied.session)
      Ok(api.reply(200, types.set_to_json(replied)))
    }
    Ok(router.DismissQuestionSet(set_id)) -> {
      use body <- result.try(api.schema_body(
        req,
        wire.question_dismiss_request_decoder(),
      ))
      use settled <- result.try(
        ledger.dismiss(
          daemon.storage,
          daemon.inbox,
          set_id,
          None,
          option.unwrap(body.revision, 0),
          option.unwrap(option.flatten(body.reason), ""),
          option.unwrap(body.via, ""),
        )
        |> result.map_error(failure),
      )
      notify(daemon, settled.session)
      Ok(api.reply(200, types.set_to_json(settled)))
    }
    Error(router.MethodNotAllowed(methods)) ->
      Ok(api.allow(methods, "unsupported questions method"))
    _ -> Error(api.Failure(404, "not_found", "unknown questions endpoint"))
  }
}

fn notify(daemon: extension.Daemon, session_id: String) -> Nil {
  let url = ledger.session_url(session_id)
  let _notified =
    daemon.session_state(session_id).state(command.ExtensionChanged(url))
  daemon.invalidate([url], [session_id], False)
}

/// Sidebar glance listing open user-facing question sets for a session.
pub fn sidebar(sidebar: extension.Sidebar) -> Result(page.Glance, String) {
  use sets <- result.try(
    ledger.list_open_user_sets(sidebar.storage, sidebar.session)
    |> result.map_error(fn(err) { failure(err).detail }),
  )
  Ok(page.Glance(
    "questions",
    list.map(sets, fn(set) {
      let title = case set.title {
        "" -> int.to_string(list.length(set.questions)) <> " questions"
        t -> api.content_preview(t, 48)
      }
      let #(badge, tone) = case set.blocking {
        True -> #("waiting", page.Warning)
        False -> #("open", page.Plain)
      }
      page.Row(set.id, title, badge, tone, "")
    }),
  ))
}

pub fn resource_url(session: String, _workspace: String) -> String {
  ledger.session_url(session)
}
