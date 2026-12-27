//// The inbox is a session's queue: every input the session will read waits
//// here as a row, in order, and the session reads it from here. Producers
//// post through `sdk/input`; the session itself stores the inputs a person
//// gives it and its own restart notice here. This module turns rows into
//// submissions and queue items. Storage itself is `mail`'s.

import albedo/records/storage/mail
import albedo/records/storage/submission.{type Submission, Submission} as submitted
import albedo_bytes/scalars
import albedo_clock
import albedo_model as types
import albedo_sdk/input
import albedo_sdk/letter.{type Letter, Letter} as mail_value
import albedo_sdk/queue
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import sqlight

/// The inbox the host hands extensions in their contexts (`sdk/input`).
/// `withdraw` and `waiting` reach one session's letters, so they keep the
/// session rule `capability.session_functions` lists them under.
pub fn extension_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(handle) { mail.initialise(storage.ledger(handle)) },
    post: fn(handle, posted) { mail.post_input(storage.ledger(handle), posted) },
    post_in: mail.post_input_in,
    post_image_event_in: post_image_event_in,
    defer_events_in: mail.defer_events_in,
    withdraw: fn(handle, session, key) {
      use _ <- result.try(storage.permit_session(
        handle,
        "albedo_sdk/input",
        "withdraw",
        session,
      ))
      mail.withdraw(storage.ledger(handle), session, key)
    },
    waiting: fn(handle, session, keys) {
      use _ <- result.try(storage.permit_session(
        handle,
        "albedo_sdk/input",
        "waiting",
        session,
      ))
      mail.still_waiting(storage.ledger(handle), session, keys)
    },
  )
}

fn post_image_event_in(
  conn: sqlight.Connection,
  event: input.ImageEvent,
) -> Result(Bool, input.Refused) {
  use exists <- result.try(
    mail.exists(conn, event.key) |> result.map_error(input.Failed),
  )
  use <- bool.guard(exists, Ok(False))
  use _ <- result.try(
    mail.check(event.text, None, event.to) |> result.map_error(input.Failed),
  )
  let letter =
    Letter(
      event.key,
      event.to,
      None,
      event.sender,
      mail_value.Event,
      event.text,
      albedo_clock.system_ms(),
    )
  let submission =
    Submission(
      ..letter_submission(letter, mail_value.Alone),
      display: event.display,
      images: event.images,
    )
  use posted <- result.try(
    mail.put(
      conn,
      letter,
      mail.Stored(
        Some(event.display),
        Some(submitted.encode(submission)),
        mail_value.Alone,
        None,
        False,
        None,
      ),
    )
    |> result.map_error(input.Failed),
  )
  case posted {
    True -> Ok(True)
    False -> Error(input.Full)
  }
}

/// The submission a plain letter delivers.
fn letter_submission(
  letter: Letter,
  delivery: mail_value.Delivery,
) -> Submission {
  let source = case letter.kind, delivery {
    mail_value.Event, mail_value.Alone -> submitted.IsolatedEvent(letter.id)
    _, _ -> submitted.Mail(letter.id, letter.kind)
  }
  Submission(
    mail.display(letter),
    mail.text(letter),
    letter.id,
    source,
    [],
    Some(letter.id),
    None,
    None,
    [],
    None,
  )
}

/// The submission a waiting row delivers: the one it carries, or the one its
/// kind makes of its text.
fn submission(row: mail.Waiting) -> Submission {
  let letter = row.letter
  let display = option.unwrap(row.display, letter.body)
  let made = fn(source) {
    Submission(
      display,
      letter.body,
      letter.sender_name,
      source,
      [],
      Some(letter.id),
      None,
      None,
      [],
      None,
    )
  }
  case row.payload, letter.kind {
    Some(payload), _ -> submitted.decode(payload)
    None, mail_value.Note -> made(submitted.Note(letter.sender_name))
    None, mail_value.Job -> made(submitted.JobWake)
    None, mail_value.Input(mail_value.Shelled) ->
      made(submitted.Shell(letter.id))
    None, mail_value.Input(mail_value.Typed)
      if letter.sender == None && letter.sender_name == "schedule"
    -> made(submitted.Scheduled)
    None, mail_value.Input(mail_value.Typed) -> made(submitted.Chat)
    None, _ -> {
      let submission = letter_submission(letter, row.delivery)
      Submission(
        ..submission,
        display: option.unwrap(row.display, submission.display),
      )
    }
  }
}

/// The row `submission` is stored as in `session`'s inbox, under its own id,
/// shown in the queue as from `sender_name`.
fn letter(
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Letter, String) {
  use id <- result.try(option.to_result(
    submission.submission_id,
    "the input has no inbox id",
  ))
  Ok(Letter(
    id,
    session,
    None,
    sender_name,
    submitted.kind(submission.source),
    submission.display,
    albedo_clock.system_ms(),
  ))
}

/// Store an input the session takes itself (a person's command) at the back
/// of its queue.
pub fn post(
  db: store.Store,
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Submission, String) {
  post_at(db, session, sender_name, submission, False)
}

/// Store the session's own notice at the front of its queue, for the next
/// turn to read first.
pub fn post_first(
  db: store.Store,
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Submission, String) {
  post_at(db, session, sender_name, submission, True)
}

fn post_at(
  db: store.Store,
  session: String,
  sender_name: String,
  submission: Submission,
  first: Bool,
) -> Result(Submission, String) {
  use stored <- result.try(
    store.query(db, insert_at(_, session, sender_name, submission, first)),
  )
  case stored {
    True -> Ok(submission)
    False -> Error("recipient's inbox is full")
  }
}

/// Store a person's input inside the caller's transaction, whole with its
/// attachments; False when the inbox is full. One the session could never
/// admit is refused here.
pub fn insert(
  connection: sqlight.Connection,
  session: String,
  sender_name: String,
  submission: Submission,
) -> Result(Bool, String) {
  insert_at(connection, session, sender_name, submission, False)
}

fn insert_at(
  connection: sqlight.Connection,
  session: String,
  sender_name: String,
  submission: Submission,
  first: Bool,
) -> Result(Bool, String) {
  use <- bool.guard(
    !submitted.bounded(submission),
    Error("prompt or activation exceeds its bounded size"),
  )
  use letter <- result.try(letter(session, sender_name, submission))
  mail.put(
    connection,
    letter,
    mail.Stored(
      display: Some(submission.display),
      payload: Some(submitted.encode(submission)),
      delivery: submitted.delivery(submission.source),
      latest: None,
      first: first,
      filed: None,
    ),
  )
}

/// Put `submission`, a person's edited message, in place of the one waiting
/// under its id; False when that one was read or dropped meanwhile.
pub fn replace(
  db: store.Store,
  session: String,
  submission: Submission,
) -> Result(Bool, String) {
  use <- bool.guard(
    !submitted.bounded(submission),
    Error("prompt or activation exceeds its bounded size"),
  )
  use id <- result.try(option.to_result(
    submission.submission_id,
    "the input has no inbox id",
  ))
  store.query(db, mail.replace_in(
    _,
    session,
    id,
    submission.display,
    submitted.encode(submission),
  ))
}

/// `session`'s waiting rows as the queue's rules see them, leaving out
/// `taken`, the rows its running turn holds. A closed session's letters and
/// job notices are left out: it reads none of them.
pub fn waiting(
  db: store.Store,
  session: String,
  taken: List(String),
  closed: Bool,
) -> Result(List(submitted.Queued), String) {
  use rows <- result.map(mail.index(db, session, taken, !closed))
  list.map(rows, fn(row) {
    let #(id, kind, delivery, bytes, created_at, event_until) = row
    submitted.Queued(id, kind, delivery, bytes, created_at, event_until)
  })
}

/// The submissions rows `ids` deliver, in the order `ids` names them; one
/// that stopped waiting meanwhile is left out.
pub fn take(
  db: store.Store,
  session: String,
  ids: List(String),
) -> Result(List(Submission), String) {
  use rows <- result.map(mail.queued_rows(db, session, ids))
  let found = dict.from_list(list.map(rows, fn(row) { #(row.letter.id, row) }))
  list.filter_map(ids, fn(id) { dict.get(found, id) |> result.map(submission) })
}

/// The longest text the queue shows of one row, in Unicode scalars.
const preview_scalars = 500

/// The first `limit` items of `session`'s queue, in the order it will be read,
/// and how many wait in all.
pub fn items(
  db: store.Store,
  session: String,
  limit: Int,
) -> Result(#(List(queue.Item), Int), String) {
  use rows <- result.try(mail.queued_first(db, session, limit))
  use total <- result.map(mail.waiting_count(db, session))
  #(list.map(rows, item), total)
}

fn item(row: mail.Waiting) -> queue.Item {
  let submission = submission(row)
  let text = scalars.take(submission.display, preview_scalars)
  queue.Item(
    id: row.letter.id,
    kind: mail_value.kind_name(row.letter.kind),
    source: submitted.source_name(submission.source),
    from: row.letter.sender_name,
    sender: row.letter.sender,
    delivery: row.delivery,
    text: text,
    text_truncated: text != submission.display,
    editable: row.letter.kind == mail_value.Input(mail_value.Typed)
      && text == submission.text
      && submission.images == []
      && submission.files == [],
    images: list.map(submission.images, fn(image) {
      let #(mime_type, width, height, bytes) = types.image_meta(image)
      queue.Image(mime_type, width, height, bytes)
    }),
    files: list.map(submission.files, fn(file) {
      queue.File(file.name, file.bytes)
    }),
    created_at: row.letter.created_at,
    position: row.position,
    attempts: row.attempts,
    last_error: row.last_error,
  )
}
