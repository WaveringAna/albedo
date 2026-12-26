//// HTTP endpoints and session sidebar glance for `/extensions/questions`.

import albedo_ext_questions/starting
import albedo_questions/ledger
import albedo_questions/types
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/http_api as api
import albedo_sdk/page
import gleam/dynamic/decode
import gleam/http.{Get, Post}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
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

fn user_sets(
  daemon: extension.Daemon,
  session_id: String,
  status: String,
) -> Result(List(types.QuestionSet), api.Failure) {
  case status {
    "open" ->
      ledger.list_open_user_sets(daemon.storage, session_id)
      |> result.map_error(failure)
    "all" ->
      ledger.list_all_user_sets(daemon.storage, session_id)
      |> result.map_error(failure)
    _ -> Error(api.invalid("status must be 'open' or 'all'"))
  }
}

pub fn dispatch(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  use query <- result.try(
    api.parameters(req, case req.method, path {
      Get, ["sessions", _] -> ["status"]
      _, _ -> []
    }),
  )
  case req.method, path {
    Get, ["sessions", session_id] -> {
      let status = list.key_find(query, "status") |> result.unwrap("open")
      use sets <- result.try(user_sets(daemon, session_id, status))
      Ok(api.reply(
        200,
        json.object([#("sets", json.array(sets, types.set_to_json))]),
      ))
    }
    Get, ["sets", set_id] -> {
      use set <- result.try(
        ledger.get(daemon.storage, set_id) |> result.map_error(failure),
      )
      Ok(api.reply(200, types.set_to_json(set)))
    }
    Post, ["sets", set_id, "answer"] -> {
      use #(raw_answers, revision, via) <- result.try(
        api.body(req, ["answers", "revision", "via"], {
          use answers <- decode.field("answers", decode.dynamic)
          use revision <- decode.optional_field("revision", 0, decode.int)
          use via <- decode.optional_field("via", "", decode.string)
          decode.success(#(answers, revision, via))
        }),
      )
      use existing <- result.try(
        ledger.get(daemon.storage, set_id) |> result.map_error(failure),
      )
      use normalized <- result.try(
        types.normalize_answers(existing.questions, raw_answers)
        |> result.map_error(api.invalid),
      )
      use settled <- result.try(
        ledger.answer(
          daemon.storage,
          daemon.inbox,
          set_id,
          None,
          revision,
          normalized,
          via,
        )
        |> result.map_error(failure),
      )
      notify(daemon, settled.session)
      Ok(api.reply(200, types.set_to_json(settled)))
    }
    Post, ["sets", set_id, "start"] -> {
      use #(index, note, via) <- result.try(
        api.body(req, ["suggestion", "note", "via"], {
          use index <- decode.field("suggestion", decode.int)
          use note <- decode.optional_field("note", "", decode.string)
          use via <- decode.optional_field("via", "", decode.string)
          decode.success(#(index, note, via))
        }),
      )
      use via <- result.try(
        types.validate_via(via) |> result.map_error(api.invalid),
      )
      use #(claimed, item, start) <- result.try(
        ledger.claim_start(daemon.storage, set_id, index, note)
        |> result.map_error(failure),
      )
      notify(daemon, claimed.session)
      let outcome = starting.run(daemon, claimed.session, item.label, start)
      use finished <- result.try(
        ledger.finish_start(
          daemon.storage,
          daemon.inbox,
          set_id,
          index,
          outcome,
          via,
        )
        |> result.map_error(failure),
      )
      notify(daemon, finished.session)
      Ok(api.reply(200, types.set_to_json(finished)))
    }
    Post, ["sets", set_id, "reply"] -> {
      use #(index, decline, note, via) <- result.try(
        api.body(req, ["suggestion", "decline", "note", "via"], {
          use index <- decode.field("suggestion", decode.int)
          use decline <- decode.optional_field("decline", False, decode.bool)
          use note <- decode.optional_field("note", "", decode.string)
          use via <- decode.optional_field("via", "", decode.string)
          decode.success(#(index, decline, note, via))
        }),
      )
      use replied <- result.try(
        ledger.reply(
          daemon.storage,
          daemon.inbox,
          set_id,
          index,
          decline,
          note,
          via,
        )
        |> result.map_error(failure),
      )
      notify(daemon, replied.session)
      Ok(api.reply(200, types.set_to_json(replied)))
    }
    Post, ["sets", set_id, "dismiss"] -> {
      use #(reason, revision, via) <- result.try(
        api.body(req, ["reason", "revision", "via"], {
          use reason <- decode.optional_field(
            "reason",
            "",
            decode.optional(decode.string) |> decode.map(option.unwrap(_, "")),
          )
          use revision <- decode.optional_field("revision", 0, decode.int)
          use via <- decode.optional_field("via", "", decode.string)
          decode.success(#(reason, revision, via))
        }),
      )
      use settled <- result.try(
        ledger.dismiss(
          daemon.storage,
          daemon.inbox,
          set_id,
          None,
          revision,
          reason,
          via,
        )
        |> result.map_error(failure),
      )
      notify(daemon, settled.session)
      Ok(api.reply(200, types.set_to_json(settled)))
    }
    _, ["sessions", _] | _, ["sets", _] ->
      Ok(api.method_not_allowed([Get], "unsupported questions method"))
    _, ["sets", _, "answer"]
    | _, ["sets", _, "dismiss"]
    | _, ["sets", _, "start"]
    | _, ["sets", _, "reply"]
    -> Ok(api.method_not_allowed([Post], "unsupported questions method"))
    _, _ -> Error(api.Failure(404, "not_found", "unknown questions endpoint"))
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
