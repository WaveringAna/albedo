//// Inputs that waited in `pending_inputs`, before the inbox held every input,
//// become inbox rows carrying their submission. A child's first task already
//// had its letter there, so that row gains the submission instead. Waiting
//// rows from before the queue had an order are numbered by arrival.

import albedo/generated/sql/records/storage/migrations/pending_inputs_inbox_sql
import albedo/records/storage/submission as submitted
import albedo_sdk/letter
import albedo_sdk/store
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub fn run(ledger: store.Store) -> Result(Nil, String) {
  store.query(ledger, fn(db) {
    store.transaction(db, fn() { move_in(db, None, False) })
  })
}

/// Move waiting inputs for the imported sessions only. The segment's
/// columns tell us whether its existing mail rows lack queue positions.
pub fn move_imported(
  db: sqlight.Connection,
  sessions: List(String),
  unpositioned_mail: Bool,
) -> Result(Nil, String) {
  move_in(db, Some(sessions), unpositioned_mail)
}

fn move_in(
  db: sqlight.Connection,
  scope: Option(List(String)),
  unpositioned_mail: Bool,
) -> Result(Nil, String) {
  // An empty string selects every session. "[]" selects none.
  let scope = case scope {
    None -> ""
    Some(sessions) -> json.array(sessions, json.string) |> json.to_string
  }
  use waiting <- result.try(pending_inputs_inbox_sql.waiting_inputs(db:, scope:))
  use _ <- result.try(
    list.try_each(waiting, fn(row) {
      let pending_inputs_inbox_sql.WaitingInputsRow(
        id,
        session,
        payload,
        accepted_at,
        stored,
      ) = row
      let #(display, kind) = submission_row(payload)
      case stored {
        1 ->
          pending_inputs_inbox_sql.move_existing_letter(
            db:,
            display: Some(display),
            payload: Some(payload),
            id:,
          )
        _ ->
          pending_inputs_inbox_sql.create_letter(
            db:,
            id: Some(id),
            session:,
            kind:,
            body: display,
            accepted_at:,
            display: Some(display),
            payload: Some(payload),
            delivery: case kind {
              "acp" -> "alone"
              _ -> "steer"
            },
          )
      }
    }),
  )
  use _ <- result.try(pending_inputs_inbox_sql.claim_delivery(db:, scope:))
  use _ <- result.try(
    pending_inputs_inbox_sql.queue_positions(
      db:,
      scope:,
      include_unpositioned: case unpositioned_mail {
        True -> "yes"
        False -> "no"
      },
    ),
  )
  pending_inputs_inbox_sql.clear_waiting_inputs(db:, scope:)
}

/// The saved submission's display text and the inbox kind it is stored as.
fn submission_row(payload: BitArray) -> #(String, String) {
  let submission = submitted.decode(payload)
  let kind = case submission.source {
    submitted.Acp -> "acp"
    submitted.Continue -> "continue"
    submitted.Mail(kind: letter.Task, ..) -> "task"
    _ -> "chat"
  }
  #(submission.display, kind)
}
