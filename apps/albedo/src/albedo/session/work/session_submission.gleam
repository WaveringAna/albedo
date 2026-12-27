//// One submission's model input and its durable user-visible event.

import albedo/observation/events as view
import albedo/records/storage/operations
import albedo/records/storage/submission.{type Submission} as submitted
import albedo/records/turn
import albedo/runtime
import albedo/session/history/session_namespace
import albedo/session/session_state
import albedo/session/work/child_failure
import albedo_model as types
import albedo_sdk/letter as mail_value
import albedo_sdk/note
import albedo_sdk/transcript
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn input(submission: Submission) -> types.Input {
  // The kernel posts its notices already framed as notices.
  let text = case submission.source {
    submitted.Note(origin) if origin == session_namespace.notice_origin ->
      submission.text
    submitted.Note(origin) -> note.wrap(origin, submission.text)
    _ -> submission.text
  }
  case submission.images {
    [] -> types.User(text)
    images -> types.UserImage(text, images)
  }
}

/// Read the retained admission after the owner's durable transition.
fn observed(
  state: session_state.State(message),
  submission: Submission,
) -> session_state.State(message) {
  case submission.operation_id {
    None -> state
    Some(id) -> observed_id(state, id, Some(display(submission)))
  }
}

fn observed_id(
  state: session_state.State(message),
  id: String,
  display: option.Option(operations.Display),
) -> session_state.State(message) {
  case operations.input_outcome(runtime.ledger(state.host), id) {
    Ok(Some(outcome)) -> session_state.emit(state, view.Input(outcome, display))
    _ -> state
  }
}

pub fn refresh_ids(
  state: session_state.State(message),
  ids: List(String),
) -> session_state.State(message) {
  list.fold(ids, state, fn(state, id) { observed_id(state, id, None) })
}

fn display_source(source: submitted.Source) -> operations.DisplaySource {
  case source {
    submitted.Chat | submitted.Scheduled -> operations.DisplayChat
    submitted.JobWake -> operations.DisplayJob
    submitted.Mail(_, mail_value.Webhook) -> operations.DisplayWebhook
    submitted.Mail(_, mail_value.Event) | submitted.IsolatedEvent(_) ->
      operations.DisplayEvent
    submitted.Mail(..) -> operations.DisplayMail
    submitted.Note(origin) -> operations.DisplayNote(origin)
    submitted.Shell(_) -> operations.DisplayShell
    submitted.Continue -> operations.DisplayContinue
    submitted.Acp -> operations.DisplayAcp
  }
}

/// The opening submissions' original human text in admission order.
pub fn human_prompt(submissions: List(Submission)) -> option.Option(String) {
  let texts =
    list.filter_map(submissions, fn(submission) {
      operations.human_text(
        submission.operation_id,
        display_source(submission.source),
        submission.title_text,
      )
      |> option.to_result(Nil)
    })
  case texts {
    [] -> None
    _ -> Some(string.join(texts, "\n\n"))
  }
}

pub fn display(submission: Submission) -> operations.Display {
  operations.Display(
    submission.display,
    display_source(submission.source),
    submission.client_id,
    submission.operation_id,
    list.map(submission.images, fn(image) {
      let #(mime_type, width, height, bytes) = types.image_meta(image)
      operations.ImageMetadata(mime_type, width, height, bytes)
    }),
    submission.title_text,
    submission.files,
  )
}

pub fn emit(
  state: session_state.State(message),
  submissions: List(Submission),
  _timestamp: Int,
) -> session_state.State(message) {
  list.fold(submissions, state, observed)
}

/// The child a failure letter reports and why it stopped, when `submission`
/// is one.
fn failed_child(
  submission: Submission,
) -> Result(#(String, mail_value.StopReason), Nil) {
  case submission.source {
    submitted.Mail(_, mail_value.Stopped(agent, reason)) -> Ok(#(agent, reason))
    _ -> Error(Nil)
  }
}

/// The submissions that share one transcript row. Failure letters from two or
/// more children collapse into the row of the first, so the parent reads one
/// summary instead of being interrupted once per child.
fn rows(submissions: List(Submission)) -> List(List(Submission)) {
  let failed =
    list.filter(submissions, fn(submission) {
      result.is_ok(failed_child(submission))
    })
  case failed {
    [first, _, ..] ->
      list.filter_map(submissions, fn(submission) {
        case result.is_ok(failed_child(submission)), submission == first {
          False, _ -> Ok([submission])
          True, True -> Ok(failed)
          True, False -> Error(Nil)
        }
      })
    _ -> list.map(submissions, fn(submission) { [submission] })
  }
}

fn row_input(row: List(Submission)) -> types.Input {
  case row {
    [first, _, ..] ->
      case first.source {
        submitted.Mail(id, _) ->
          types.User(child_failure.batch(id, list.filter_map(row, failed_child)))
        _ -> input(first)
      }
    [only] -> input(only)
    [] -> types.User("")
  }
}

/// Where each submission's event lands: members of a row share its position.
pub fn commits(
  submissions: List(Submission),
  offset: Int,
) -> List(operations.Commit) {
  rows(submissions)
  |> list.index_map(fn(row, index) {
    list.filter_map(row, committed(_, offset + index))
  })
  |> list.flatten
}

fn committed(
  submission: Submission,
  row_position: Int,
) -> Result(operations.Commit, Nil) {
  // A continuation's row is its prompt; its marker, not a submission
  // event, says where the user asked for it.
  let position = case submission.source {
    submitted.Continue -> None
    _ -> Some(row_position)
  }
  case submission.operation_id {
    None ->
      case submission.source, submission.submission_id {
        submitted.Mail(id, _), _
        | submitted.IsolatedEvent(id), _
        | submitted.JobWake, Some(id)
        -> Ok(operations.Commit(id, position, display(submission)))
        _, _ -> Error(Nil)
      }
    Some(id) -> Ok(operations.Commit(id, position, display(submission)))
  }
}

/// What each row `submissions` commit is, by its position: a person's words
/// as they were typed, a letter, or a note from its origin. The kernel's
/// notices and the prompt of a continuation show nothing.
pub fn kinds(
  submissions: List(Submission),
  offset: Int,
) -> List(#(Int, transcript.Kind)) {
  rows(submissions)
  |> list.index_map(fn(row, index) { #(offset + index, row_kind(row)) })
}

fn row_kind(row: List(Submission)) -> transcript.Kind {
  case row {
    [] -> transcript.Said(None)
    [first, ..] -> submission_row_kind(row, first)
  }
}

fn submission_row_kind(
  row: List(Submission),
  first: Submission,
) -> transcript.Kind {
  case first.source, first.skill {
    submitted.Mail(..), _ | submitted.IsolatedEvent(_), _ -> transcript.Letter
    submitted.JobWake, _ -> transcript.Note("job", first.display)
    submitted.Continue, _ -> transcript.Notice
    submitted.Note(origin), _ if origin == session_namespace.notice_origin ->
      transcript.Notice
    submitted.Note(origin), _ -> transcript.Note(origin, first.display)
    submitted.Chat, Some(skill) -> transcript.Activation(first.display, skill)
    submitted.Scheduled, _ -> transcript.Scheduled(first.display)
    submitted.Chat, None | submitted.Acp, _ | submitted.Shell(_), _ ->
      transcript.Said(said_display(row, first.display))
  }
}

fn said_display(
  row: List(Submission),
  display: String,
) -> option.Option(String) {
  case row_input(row) {
    types.User(text) | types.UserImage(text, _) if text != display ->
      Some(display)
    _ -> None
  }
}

/// Shell rows share the steering transaction without claiming ordinary input identities.
pub fn shells(
  submissions: List(Submission),
  offset: Int,
) -> List(#(Int, String)) {
  rows(submissions)
  |> list.index_map(fn(row, index) {
    list.filter_map(row, fn(submission) {
      case submission.source {
        submitted.Shell(id) -> Ok(#(offset + index, id))
        _ -> Error(Nil)
      }
    })
  })
  |> list.flatten
}

/// What `submissions` commit, one row each. A continuation commits its prompt
/// too: the model read it, so every later request must carry it in place.
pub fn inputs(submissions: List(Submission)) -> List(types.Input) {
  list.map(rows(submissions), row_input)
}

/// For each row of `inputs`, whether it only rides along (`turn.rides`).
pub fn riding(submissions: List(Submission)) -> List(Bool) {
  list.map(rows(submissions), fn(row) {
    case row {
      [first, ..] -> turn.rides(first)
      [] -> False
    }
  })
}

pub fn membership(
  state: session_state.State(message),
  _id: String,
) -> session_state.State(message) {
  list.fold(state.active_submissions, state, observed)
}
