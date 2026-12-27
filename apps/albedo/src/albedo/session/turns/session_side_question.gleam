//// Read-only capture and one metered inference attempt, outside the parent run.

import albedo/agent/context/provider_request
import albedo/agent/model_loop/loop
import albedo/generated/sql/session/turns/session_side_question_sql
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/side_question
import albedo/records/storage/requests
import albedo/records/turn
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/history/session_provider
import albedo/session/work/session_run
import albedo_bytes/ids
import albedo_clock
import albedo_model as types
import albedo_model/refusal
import albedo_sdk/history
import albedo_sdk/note
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Whether `session` has a persisted side question row.
pub fn has(ledger: store.Store, session: String) -> Result(Bool, String) {
  store.reading(ledger, fn(connection) {
    session_side_question_sql.has(db: connection, session: session)
    |> result.map(list.map(_, fn(_) { Nil }))
  })
  |> result.map(fn(rows) { rows != [] })
}

/// Persists `exchange` for `session` so a restart preserves its state.
pub fn save(
  ledger: store.Store,
  session: String,
  exchange: side_question.Exchange,
) -> Result(Nil, String) {
  let #(status, answer, checkpoint, failure, cont_status, cont_session) = case
    exchange.progress
  {
    side_question.Running(..) -> #("running", None, None, None, None, None)
    side_question.Cancelled -> #("cancelled", None, None, None, None, None)
    side_question.Failed(reason) -> #(
      "failed",
      None,
      None,
      Some(reason),
      None,
      None,
    )
    side_question.Answered(text, cp, continuation) -> {
      let #(cs, cid) = case continuation {
        side_question.NotContinued -> #("none", None)
        side_question.Continuing(target) -> #("continuing", Some(target))
        side_question.Continued(target) -> #("continued", Some(target))
      }
      #("answered", Some(text), Some(cp), None, Some(cs), cid)
    }
  }
  store.writing(ledger, fn(connection) {
    session_side_question_sql.save(
      db: connection,
      session: Some(session),
      id: exchange.id,
      question: exchange.question,
      asked_at: exchange.asked_at,
      dismissed: case exchange.dismissed {
        True -> 1
        False -> 0
      },
      status: status,
      answer: answer,
      checkpoint: checkpoint,
      failure: failure,
      continuation_status: cont_status,
      continuation_session: cont_session,
    )
  })
}

/// Loads the latest side question for `session`; marks an interrupted `running`
/// row failed and clears continuations whose target session no longer exists.
pub fn load(
  ledger: store.Store,
  session: String,
) -> Result(Option(side_question.Exchange), String) {
  use rows <- result.try(
    store.reading(ledger, fn(connection) {
      session_side_question_sql.load(db: connection, session: session)
      |> result.map(
        list.map(_, fn(row) {
          let id = row.id
          let question = row.question
          let asked_at = row.asked_at
          let dismissed = row.dismissed != 0
          let status = row.status
          let answer = row.answer
          let checkpoint = row.checkpoint
          let failure = row.failure
          let cont_status = row.continuation_status
          let cont_session = row.continuation_session
          let cont_exists = row.exists != 0
          #(
            id,
            question,
            asked_at,
            dismissed,
            status,
            answer,
            checkpoint,
            failure,
            cont_status,
            cont_session,
            cont_exists,
          )
        }),
      )
    }),
  )
  case list.first(rows) {
    Error(Nil) -> Ok(None)
    Ok(#(
      id,
      question,
      asked_at,
      dismissed,
      status,
      answer,
      checkpoint,
      failure,
      cont_status,
      cont_session,
      cont_exists,
    )) -> {
      let #(progress, repair) = case status, answer, checkpoint {
        "running", _, _ -> #(
          side_question.Failed("side question interrupted by daemon restart"),
          True,
        )
        "cancelled", _, _ -> #(side_question.Cancelled, False)
        "failed", _, _ -> #(
          side_question.Failed(option.unwrap(failure, "side question failed")),
          False,
        )
        "answered", Some(text), Some(cp) -> {
          let #(cont, repair) =
            resolve_continuation(cont_status, cont_session, cont_exists)
          #(side_question.Answered(text, cp, cont), repair)
        }
        _, _, _ -> #(side_question.Failed("side question unavailable"), True)
      }
      let exchange =
        side_question.Exchange(id, question, asked_at, dismissed, progress)
      case repair {
        True -> {
          let _saved = save(ledger, session, exchange)
          Nil
        }
        False -> Nil
      }
      Ok(Some(exchange))
    }
  }
}

fn resolve_continuation(
  cont_status: Option(String),
  cont_session: Option(String),
  cont_exists: Bool,
) -> #(side_question.Continuation, Bool) {
  case cont_status, cont_session, cont_exists {
    Some("continued"), Some(target), True -> #(
      side_question.Continued(target),
      False,
    )
    Some("continued"), _, False -> #(side_question.NotContinued, True)
    Some("continuing"), Some(target), True -> #(
      side_question.Continued(target),
      True,
    )
    Some("continuing"), _, False -> #(side_question.NotContinued, True)
    _, _, _ -> #(side_question.NotContinued, False)
  }
}

pub type Capture {
  Capture(
    host: runtime.Runtime,
    home: String,
    info: conversation.Info,
    prepared: runtime.Prepared,
    pin: provider_request.Pin,
  )
}

pub type Answer {
  Answer(text: String, checkpoint: Int)
}

pub fn start(
  capture: Capture,
  question: String,
  owner: process.Subject(message),
  finished: fn(session_run.Supervised(Answer)) -> message,
) -> #(process.Pid, turn.Latch) {
  session_run.supervised(
    owner,
    300_000,
    fn(stop) { generate(capture, question, owner, stop) },
    finished,
  )
}

fn generate(
  capture: Capture,
  question: String,
  owner: process.Subject(message),
  stop: turn.Latch,
) -> Result(Answer, String) {
  let Capture(host, home, info, prepared, pin) = capture
  let ledger = runtime.ledger(host)
  use boundary <- result.try(history.snapshot(storage.host(ledger), info.id))
  use _ <- result.try(case boundary.upper {
    0 -> Error("there is no conversation to ask about yet")
    _ -> Ok(Nil)
  })
  use route <- result.try(session_provider.route(host, home, info, info.effort))
  use inputs <- result.try(session_history.entries_through(
    ledger,
    info.id,
    route.profile,
    route.protocol,
    boundary.upper,
  ))
  let upstream = session_run.stoppable(route.upstream, owner, stop)
  use #(request, _) <- result.try(provider_request.rebuild(
    host,
    prepared,
    route.model,
    upstream.resolved_effort,
    pin,
    upstream,
    list.reverse(inputs),
  ))
  let prompt =
    note.wrap(
      "side-question",
      "The user is asking a side question. The main task continues separately and does not wait for this answer. Answer in one reply from what this conversation already contains. Do not call tools: none will run, so nothing can be read, executed or looked up for this answer. If the conversation does not contain the answer, say so. Do not continue the main task.",
    )
    <> "\n\n"
    <> question
  let request =
    types.Request(
      ..request,
      input: list.append(request.input, [
        transcript.stamp(types.User(prompt), Some(albedo_clock.system_ms())),
      ]),
      options: types.Options(..request.options, patient: False),
    )
  let prefix =
    requests.direct_prefix(
      option.unwrap(request.instructions, ""),
      request.tools,
      request.input,
    )
  use reply <- result.try(loop.side(
    loop.CallContext(
      ledger,
      upstream,
      info.id,
      route.profile,
      ids.random_hex(16),
      None,
    ),
    request,
    prefix,
  ))
  use text <- result.try(case string.trim(reply.text), reply.finish {
    _, types.ContentFiltered(category, explanation) ->
      Error(refusal.filtered(category, explanation))
    "", types.ToolCalls ->
      Error("the model asked for a tool; a side question cannot run tools")
    "", _ -> Error("the model returned no answer")
    _, types.LengthLimit ->
      Ok(reply.text <> "\n\n[Answer cut at the model output limit.]")
    _, _ -> Ok(reply.text)
  })
  let text = case string.code_unit_size(text) > 65_536 {
    True ->
      shell_commands.prefix(text, 65_480)
      <> "\n\n[Answer cut at the side question limit.]"
    False -> text
  }
  Ok(Answer(text, boundary.upper))
}
