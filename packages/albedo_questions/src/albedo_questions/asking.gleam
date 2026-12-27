//// Asking the person, for the questions route and for an extension that
//// presents the set somewhere else, such as a Discord DM. Creating and
//// announcing are separate so a presenter can show the set before the turn
//// is told to wait for it. The caller reads its own context and passes what
//// these need, since a library declares no capability.

import albedo_questions/ledger
import albedo_questions/types.{type QuestionSet}
import albedo_sdk/command
import albedo_sdk/input
import albedo_sdk/storage
import gleam/dynamic.{type Dynamic}
import gleam/option.{None}
import gleam/result

const subagent_refusal =
  "subagents cannot ask the user directly; pass to=\"parent\" (or another agent's name or session id) so your parent can answer or decide whether to ask the user"

/// Stores an open set `session` asks the person. Only a top-level session
/// may: pass whether the session has a family record as `subagent`.
pub fn create(
  caller: storage.Storage,
  inbox: input.Inbox,
  session: String,
  subagent: Bool,
  raw_questions: Dynamic,
  title: String,
  blocking: Bool,
) -> Result(QuestionSet, ledger.Error) {
  use questions <- result.try(
    types.parse_questions(raw_questions) |> result.map_error(ledger.Invalid),
  )
  case subagent {
    True -> Error(ledger.Forbidden(subagent_refusal))
    False ->
      ledger.create(
        caller,
        inbox,
        session,
        "",
        None,
        "",
        title,
        blocking,
        questions,
      )
  }
}

/// Tells the asking session's clients its sets changed, through the
/// session's own `state`. A blocking set also ends the turn once this step's
/// calls finish.
pub fn announce(state: command.Context, set: QuestionSet) -> Nil {
  let _notified =
    state.state(command.ExtensionChanged(ledger.session_url(set.session)))
  case set.blocking {
    True -> {
      let _quieted = state.state(command.QuietTurn(turn: None, waits: True))
      Nil
    }
    False -> Nil
  }
}
