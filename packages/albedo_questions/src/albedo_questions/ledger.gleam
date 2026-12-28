//// SQLite persistence and atomic inbox delivery for question sets. The
//// `questions` extension owns the table. Every function takes its caller's
//// storage handle and runs under the owner's (`storage.as_owner`), so an
//// extension that presents sets elsewhere declares
//// `extension.FeaturePlugin(ledger.owner())`.

import albedo_bytes/ids
import albedo_clock
import albedo_questions/generated/sql/ledger_sql
import albedo_questions/types.{
  type AnswerEntry, type OptionItem, type Question, type QuestionSet, type Start,
  Open, QuestionSet,
}
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/storage
import albedo_sqlite
import albedo_wire_router as router
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

pub const tables = ["question_sets"]

/// The owner of the question tables.
pub fn owner() -> storage.Owner {
  storage.owned_by("questions", tables)
}

/// How many sets were asked from `since` up to `until`, in milliseconds,
/// across every session.
pub fn asked(
  caller: storage.Storage,
  since: Int,
  until: Int,
) -> Result(Int, String) {
  use store <- result.try(storage.as_owner(caller, owner(), None))
  storage.reading(store, ledger_sql.count_asked(db: _, since:, until:))
  |> albedo_sqlite.first(missing: "count answered no row")
}

/// The owner's handle for `caller`, for the sets `session` asked or was
/// asked. The questions extension reads its own table for any session, as it
/// did before this library held the SQL, so its service's unbound handle
/// passes. Any other caller must be allowed that session's data.
fn owned(
  caller: storage.Storage,
  session: String,
) -> Result(storage.Storage, Error) {
  case storage.as_owner(caller, owner(), Some(session)) {
    Ok(handle) -> Ok(handle)
    Error(refused) ->
      case storage.as_owner(caller, owner(), None) {
        // `as_owner` answers the caller's own handle only to the owner.
        Ok(handle) if handle == caller -> Ok(handle)
        _ -> Error(Storage(refused))
      }
  }
}

/// The owner's handle for a call keyed by a set's id. The caller cannot name
/// the session before the row is read, and a set's id is given only to the
/// session that asked it, the agent it is addressed to, and the person's
/// clients, so holding it is what admits the call.
fn by_id(caller: storage.Storage) -> Result(storage.Storage, Error) {
  storage.as_owner(caller, owner(), None) |> result.map_error(Storage)
}

pub const max_open_per_session = 32

const max_page = 100

/// How long a start may stay unfinished before it can be tried again. The
/// daemon can stop between claiming a start and recording its session.
const start_claim_ms = 300_000

pub type Error {
  Invalid(String)
  NotFound
  Forbidden(String)
  Conflict(String)
  Full
  Storage(String)
}

pub fn session_url(session: String) -> String {
  router.path(router.ListSessionQuestions(session))
}

fn from_row(row: ledger_sql.SetRow) -> Result(QuestionSet, Error) {
  use status <- result.try(
    types.parse_status(row.status) |> result.map_error(Storage),
  )
  use questions <- result.try(
    types.decode_stored_questions(row.questions_json)
    |> result.map_error(Storage),
  )
  use answers <- result.try(
    types.decode_stored_answers(row.answers_json) |> result.map_error(Storage),
  )
  Ok(QuestionSet(
    id: row.id,
    session: row.session,
    asker_name: row.asker_name,
    target_session: row.target_session,
    target_name: row.target_name,
    title: row.title,
    blocking: row.blocking == 1,
    status:,
    questions:,
    answers:,
    reason: row.reason,
    revision: row.revision,
    created_at: row.created_at,
    updated_at: row.updated_at,
    settled_at: row.settled_at,
    settled_via: row.settled_via,
  ))
}

/// Creates a new open question set. When `target_session` is `Some(target)`,
/// posts `<question-request>` to the target agent's inbox in the same
/// transaction so the agent receives it immediately.
pub fn create(
  caller: storage.Storage,
  inbox: input.Inbox,
  session: String,
  asker_name: String,
  target_session: Option(String),
  target_name: String,
  title: String,
  blocking: Bool,
  questions: List(Question),
) -> Result(QuestionSet, Error) {
  use title <- result.try(
    types.validate_title(title) |> result.map_error(Invalid),
  )
  let id = "q_" <> ids.random_hex(8)
  let now = albedo_clock.system_ms()
  let questions_json = json.to_string(types.questions_to_json(questions))
  let blocking_int = case blocking {
    True -> 1
    False -> 0
  }
  use store <- result.try(owned(caller, session))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use open_count <- result.try(
      ledger_sql.count_open_sets(db: db, session: session)
      |> albedo_sqlite.first(missing: "count answered no row")
      |> result.map_error(Storage),
    )
    use <- bool.guard(open_count >= max_open_per_session, Error(Full))
    use row <- result.try(
      ledger_sql.insert_set(
        db: db,
        id: id,
        session: session,
        asker_name: asker_name,
        target_session: target_session,
        target_name: target_name,
        title: title,
        blocking: blocking_int,
        questions_json: questions_json,
        now: now,
      )
      |> albedo_sqlite.first(missing: "insert returned no question set")
      |> result.map_error(Storage),
    )
    use created <- result.try(from_row(row))
    case target_session {
      None -> Ok(created)
      Some(target_id) ->
        post_agent_request(db, inbox, session, asker_name, target_id, created)
    }
  })
}

fn post_agent_request(
  db: sqlight.Connection,
  inbox: input.Inbox,
  session: String,
  asker_name: String,
  target_id: String,
  created: QuestionSet,
) -> Result(QuestionSet, Error) {
  let from_label = case asker_name {
    "" -> session
    other -> other
  }
  let posted =
    input.Input(
      to: target_id,
      from: input.Agent(session, from_label),
      kind: letter.RequestLetter,
      text: format_request_for_agent(created),
      display: format_request_display(created),
      delivery: letter.Steer,
      key: input.Once("questions:ask:" <> created.id),
    )
  use _ <- result.map(
    inbox.post_in(db, posted)
    |> result.map_error(fn(refused) {
      case refused {
        input.Full ->
          Conflict("target agent's inbox is full; try again shortly")
        input.Failed(msg) -> Storage(msg)
      }
    }),
  )
  created
}

pub fn get(caller: storage.Storage, id: String) -> Result(QuestionSet, Error) {
  use store <- result.try(by_id(caller))
  storage.snapshot(store, load_in(_, id))
}

pub fn list_open_user_sets(
  caller: storage.Storage,
  session: String,
) -> Result(List(QuestionSet), Error) {
  use store <- result.try(owned(caller, session))
  storage.snapshot(store, fn(db) {
    use rows <- result.try(
      ledger_sql.list_open_user_sets(db: db, session: session, limit: max_page)
      |> result.map_error(Storage),
    )
    list.try_map(rows, from_row)
  })
}

pub fn list_all_user_sets(
  caller: storage.Storage,
  session: String,
) -> Result(List(QuestionSet), Error) {
  use store <- result.try(owned(caller, session))
  storage.snapshot(store, fn(db) {
    use rows <- result.try(
      ledger_sql.list_all_user_sets(db: db, session: session, limit: max_page)
      |> result.map_error(Storage),
    )
    list.try_map(rows, from_row)
  })
}

pub fn list_session_sets(
  caller: storage.Storage,
  session: String,
) -> Result(List(QuestionSet), Error) {
  use store <- result.try(owned(caller, session))
  storage.snapshot(store, fn(db) {
    use rows <- result.try(
      ledger_sql.list_session_sets(db: db, session: session, limit: max_page)
      |> result.map_error(Storage),
    )
    list.try_map(rows, from_row)
  })
}

/// Settles an open question set with typed answers and atomically posts
/// `<answers>` to the asking session's inbox (`delivery: Steer`).
pub fn answer(
  caller: storage.Storage,
  inbox: input.Inbox,
  id: String,
  by_agent: Option(#(String, String)),
  expected_revision: Int,
  answers: Dict(String, AnswerEntry),
  via: String,
) -> Result(QuestionSet, Error) {
  use via <- result.try(types.validate_via(via) |> result.map_error(Invalid))
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use _ <- result.try(check_can_answer(current, by_agent))
    use <- bool.guard(
      types.suggests(current),
      Error(Invalid("start a suggestion instead of answering it")),
    )
    let answers_json =
      Some(json.to_string(types.answers_to_json(current.questions, answers)))
    use settled <- result.try(settle_in(
      db,
      id,
      "answered",
      answers_json,
      "",
      via,
      expected_revision,
      now,
    ))
    let #(from, kind) = case by_agent {
      None -> #(input.Person, letter.Input(letter.Typed))
      Some(#(agent_id, agent_name)) -> #(
        input.Agent(agent_id, agent_name),
        letter.Answer(unreviewed: False),
      )
    }
    let posted =
      input.Input(
        to: settled.session,
        from: from,
        kind: kind,
        text: format_answers_for_model(settled),
        display: format_answers_display(settled),
        delivery: letter.Steer,
        key: input.Once("questions:answer:" <> settled.id),
      )
    use _ <- result.map(
      inbox.post_in(db, posted)
      |> result.map_error(fn(refused) {
        case refused {
          input.Full -> Conflict("the session's inbox is full")
          input.Failed(msg) -> Storage(msg)
        }
      }),
    )
    settled
  })
}

/// Dismisses an open question set and atomically posts the dismissal to the
/// asking session's inbox (`delivery: Steer`). Dismissing suggestions leaves
/// a note for the session's next turn instead, since no turn waits on them.
pub fn dismiss(
  caller: storage.Storage,
  inbox: input.Inbox,
  id: String,
  by_agent: Option(#(String, String)),
  expected_revision: Int,
  reason: String,
  via: String,
) -> Result(QuestionSet, Error) {
  use reason <- result.try(
    types.validate_reason(reason) |> result.map_error(Invalid),
  )
  use via <- result.try(types.validate_via(via) |> result.map_error(Invalid))
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use _ <- result.try(check_can_answer(current, by_agent))
    use settled <- result.try(settle_in(
      db,
      id,
      "dismissed",
      None,
      reason,
      via,
      expected_revision,
      now,
    ))
    let #(from, kind) = case by_agent {
      None -> #(input.Person, letter.Input(letter.Typed))
      Some(#(agent_id, agent_name)) -> #(
        input.Agent(agent_id, agent_name),
        letter.Answer(unreviewed: False),
      )
    }
    let posted = case types.suggests(settled) {
      True -> dismissed_note(settled)
      False ->
        input.Input(
          to: settled.session,
          from: from,
          kind: kind,
          text: format_dismissed_for_model(settled),
          display: format_dismissed_display(settled),
          delivery: letter.Steer,
          key: input.Once("questions:dismiss:" <> settled.id),
        )
    }
    use _ <- result.map(
      inbox.post_in(db, posted)
      |> result.map_error(fn(refused) {
        case refused {
          input.Full -> Conflict("the session's inbox is full")
          input.Failed(msg) -> Storage(msg)
        }
      }),
    )
    settled
  })
}

fn dismissed_note(set: QuestionSet) -> input.Input {
  let display = format_dismissed_display(set)
  input.Input(
    ..input.note(
      set.session,
      "questions",
      display,
      "The user dismissed your suggested sessions ("
        <> named(set)
        <> ") without starting the rest.",
    ),
    key: input.Once("questions:dismiss:" <> set.id),
  )
}

/// Takes the suggestion at `index` for one caller to start. A suggestion
/// that has a session, or that another caller is starting, is a conflict. A
/// failed or declined one can be started again. `note` is what the person
/// wrote for the new session.
pub fn claim_start(
  caller: storage.Storage,
  id: String,
  index: Int,
  note: String,
) -> Result(#(QuestionSet, OptionItem, Start), Error) {
  use note <- result.try(types.validate_note(note) |> result.map_error(Invalid))
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use _ <- result.try(check_can_answer(current, None))
    use #(item, start) <- result.try(
      types.suggestion(current, index)
      |> result.replace_error(Invalid("this set has no such suggestion")),
    )
    use _ <- result.try(case start.state {
      types.Ready | types.Failed(_) | types.Declined -> Ok(Nil)
      types.Starting(at) if now - at > start_claim_ms -> Ok(Nil)
      types.Starting(_) -> Error(Conflict("this session is already starting"))
      types.Started(_) -> Error(Conflict("this session was already started"))
    })
    use claimed <- result.map(update_questions(
      db,
      id,
      types.with_start(current, index, fn(start) {
        types.Start(..start, state: types.Starting(now), note:)
      }),
      now,
    ))
    #(claimed, item, types.Start(..start, note:))
  })
}

/// Records what came of a claimed start and leaves the suggesting session a
/// note for its next turn, without starting one. The set is answered once
/// every suggestion is started or declined.
pub fn finish_start(
  caller: storage.Storage,
  inbox: input.Inbox,
  id: String,
  index: Int,
  outcome: Result(String, String),
  via: String,
) -> Result(QuestionSet, Error) {
  use via <- result.try(types.validate_via(via) |> result.map_error(Invalid))
  let now = albedo_clock.system_ms()
  let state = case outcome {
    Ok(session) -> types.Started(session)
    Error(error) -> types.Failed(error)
  }
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use #(item, _) <- result.try(
      types.suggestion(current, index)
      |> result.replace_error(Invalid("this set has no such suggestion")),
    )
    let questions =
      types.with_start(current, index, fn(start) {
        types.Start(..start, state:)
      })
    use updated <- result.try(update_questions(db, id, questions, now))
    // A note that cannot be posted costs the agent a line, not the session.
    let _posted = case outcome {
      Ok(session) ->
        inbox.post_in(db, started_note(updated, item, session, via))
      Error(_) -> Ok(False)
    }
    settle_decided(db, updated, via, now)
  })
}

fn settle_decided(
  db: sqlight.Connection,
  set: QuestionSet,
  via: String,
  now: Int,
) -> Result(QuestionSet, Error) {
  use <- bool.guard(
    set.status != Open || !types.all_decided(set.questions),
    Ok(set),
  )
  let answers =
    types.answers_to_json(set.questions, types.started_answers(set.questions))
  settle_in(
    db,
    set.id,
    "answered",
    Some(json.to_string(answers)),
    "",
    via,
    0,
    now,
  )
}

/// Records what the person said about a suggestion without starting it: no,
/// a note, or both. A note is the person writing to the suggesting session,
/// so it reaches that session as their message. A no without one waits for
/// the session's next turn.
pub fn reply(
  caller: storage.Storage,
  inbox: input.Inbox,
  id: String,
  index: Int,
  decline: Bool,
  note: String,
  via: String,
) -> Result(QuestionSet, Error) {
  use note <- result.try(types.validate_note(note) |> result.map_error(Invalid))
  use via <- result.try(types.validate_via(via) |> result.map_error(Invalid))
  use <- bool.guard(
    !decline && note == "",
    Error(Invalid("decline the suggestion, write a note, or both")),
  )
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use _ <- result.try(check_can_answer(current, None))
    use #(item, start) <- result.try(
      types.suggestion(current, index)
      |> result.replace_error(Invalid("this set has no such suggestion")),
    )
    use _ <- result.try(case start.state {
      types.Ready | types.Failed(_) | types.Declined -> Ok(Nil)
      types.Starting(_) -> Error(Conflict("this session is already starting"))
      types.Started(_) -> Error(Conflict("this session was already started"))
    })
    let state = case decline {
      True -> types.Declined
      False -> start.state
    }
    use updated <- result.try(update_questions(
      db,
      id,
      types.with_start(current, index, fn(start) {
        types.Start(..start, state:, note:)
      }),
      now,
    ))
    use _ <- result.try(
      inbox.post_in(db, reply_input(updated, item, decline, note, via))
      |> result.map_error(fn(refused) {
        case refused {
          input.Full -> Conflict("the session's inbox is full")
          input.Failed(msg) -> Storage(msg)
        }
      }),
    )
    settle_decided(db, updated, via, now)
  })
}

fn reply_input(
  set: QuestionSet,
  item: OptionItem,
  decline: Bool,
  note: String,
  via: String,
) -> input.Input {
  let #(said, shown) = case decline {
    True -> #("declined", "declined ")
    False -> #("wrote a note about, and has not started,", "note on ")
  }
  let text =
    "The user "
    <> said
    <> " your suggested session \""
    <> item.label
    <> "\" from "
    <> named(set)
    <> "."
  let display = shown <> item.label <> types.via_phrase(via)
  case note {
    "" -> input.note(set.session, "questions", display, text)
    _ ->
      input.Input(
        to: set.session,
        from: input.Person,
        kind: letter.Input(letter.Typed),
        text: text <> " Their note:\n" <> note,
        display: display <> ": " <> note,
        delivery: letter.Steer,
        key: input.Unkeyed,
      )
  }
}

fn started_note(
  set: QuestionSet,
  item: OptionItem,
  session: String,
  via: String,
) -> input.Input {
  input.Input(
    ..input.note(
      set.session,
      "questions",
      "started " <> item.label <> types.via_phrase(via),
      "The user started your suggested session \""
        <> item.label
        <> "\" from "
        <> named(set)
        <> ". The daemon already created it as session "
        <> session
        <> " with the task you gave"
        <> case item.start {
        Some(types.Start(note:, ..)) if note != "" ->
          " and their note: " <> note <> "\n"
        _ -> ". "
      }
        <> "Do not start it again.",
    ),
    key: input.Once("questions:start:" <> session),
  )
}

fn update_questions(
  db: sqlight.Connection,
  id: String,
  questions: List(Question),
  now: Int,
) -> Result(QuestionSet, Error) {
  use row <- result.try(
    ledger_sql.update_questions(
      db: db,
      questions_json: json.to_string(types.questions_to_json(questions)),
      now: now,
      id: id,
    )
    |> albedo_sqlite.first(missing: "the question set is gone")
    |> result.map_error(Storage),
  )
  from_row(row)
}

/// Withdraws an open question set owned by `session`. If it targeted another
/// agent, leaves a NextTurn note so that agent knows not to answer it.
pub fn withdraw(
  caller: storage.Storage,
  inbox: input.Inbox,
  session: String,
  id: String,
  reason: String,
) -> Result(QuestionSet, Error) {
  use reason <- result.try(
    types.validate_reason(reason) |> result.map_error(Invalid),
  )
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use <- bool.guard(
      current.session != session,
      Error(Forbidden("only the asking session can withdraw this question set")),
    )
    use <- bool.guard(
      current.status != Open,
      Error(Conflict(
        "question set is already " <> types.status_name(current.status),
      )),
    )
    use settled <- result.try(settle_in(
      db,
      id,
      "withdrawn",
      None,
      reason,
      "",
      0,
      now,
    ))
    case settled.target_session {
      None -> Ok(settled)
      Some(target_id) -> {
        let heading = case settled.title {
          "" -> settled.id
          t -> t <> " (" <> settled.id <> ")"
        }
        let detail = case reason {
          "" -> "Question set " <> heading <> " was withdrawn by the asker."
          r ->
            "Question set " <> heading <> " was withdrawn by the asker: " <> r
        }
        let note =
          input.Input(
            ..input.note(
              target_id,
              "questions",
              "question withdrawn: " <> heading,
              detail,
            ),
            key: input.Once("questions:withdraw:" <> settled.id),
          )
        let _notified = inbox.post_in(db, note)
        Ok(settled)
      }
    }
  })
}

/// Promotes an open async question set owned by `session` to blocking.
pub fn promote_blocking(
  caller: storage.Storage,
  session: String,
  id: String,
) -> Result(QuestionSet, Error) {
  let now = albedo_clock.system_ms()
  use store <- result.try(by_id(caller))
  storage.query(store, fn(db) {
    use <- storage.transaction_with(db, Storage)
    use current <- result.try(load_in(db, id))
    use <- bool.guard(
      current.session != session,
      Error(Forbidden("only the asking session can wait on this question set")),
    )
    use <- bool.guard(
      current.status != Open,
      Error(Conflict(
        "question set is already " <> types.status_name(current.status),
      )),
    )
    use rows <- result.try(
      ledger_sql.promote_blocking(db: db, now: now, id: id, session: session)
      |> result.map_error(Storage),
    )
    use row <- result.try(case rows {
      [row, ..] -> Ok(row)
      [] -> Error(Conflict("question set changed concurrently"))
    })
    from_row(row)
  })
}

fn load_in(db: sqlight.Connection, id: String) -> Result(QuestionSet, Error) {
  use rows <- result.try(
    ledger_sql.get_set(db: db, id: id) |> result.map_error(Storage),
  )
  case rows {
    [row, ..] -> from_row(row)
    [] -> Error(NotFound)
  }
}

fn check_can_answer(
  current: QuestionSet,
  by_agent: Option(#(String, String)),
) -> Result(Nil, Error) {
  case current.status {
    Open ->
      case by_agent, current.target_session {
        None, None -> Ok(Nil)
        None, Some(_) ->
          Error(Forbidden(
            "this question set is addressed to an agent, not the user",
          ))
        Some(#(agent_id, _)), Some(target_id) if agent_id == target_id -> Ok(Nil)
        Some(_), None ->
          Error(Forbidden("this question set is addressed to the user"))
        Some(_), Some(_) ->
          Error(Forbidden("this question set is addressed to another agent"))
      }
    other ->
      Error(Conflict("question set is already " <> types.status_name(other)))
  }
}

fn settle_in(
  db: sqlight.Connection,
  id: String,
  status: String,
  answers_json: Option(String),
  reason: String,
  via: String,
  expected_revision: Int,
  now: Int,
) -> Result(QuestionSet, Error) {
  use rows <- result.try(
    ledger_sql.settle_set(
      db: db,
      status: status,
      answers_json: answers_json,
      reason: reason,
      via: via,
      now: now,
      id: id,
      expected_revision: expected_revision,
    )
    |> result.map_error(Storage),
  )
  case rows {
    [row, ..] -> from_row(row)
    [] -> Error(Conflict("question set was already updated"))
  }
}

// --- Message formatting for model and transcript display ---

/// What the asking session reads when `set` is answered. The person's answers
/// come in an `<answers>` block. An agent's are the body of its `<mail>`, which
/// frames them already, so they open with a line naming the set instead.
pub fn format_answers_for_model(set: QuestionSet) -> String {
  let answers = option.unwrap(set.answers, dict.new())
  let bullets =
    list.map(set.questions, fn(q) {
      let entry = dict.get(answers, q.id) |> result.unwrap(types.blank_answer())
      let summary = case types.answer_summary(entry), entry.note {
        None, "" -> "(blank / skipped)"
        None, _ -> "(no choice, only a note)"
        Some(text), _ -> text
      }
      "- " <> q.id <> " (" <> q.label <> "): " <> summary <> note_line(entry)
    })
  let values_json = json.to_string(types.values_to_json(set.questions, answers))
  let body = string.join(bullets, "\n") <> "\n\ntyped values: " <> values_json
  let hint =
    "call `await questions.get(\""
    <> set.id
    <> "\")` in python for typed `.resolved` and `.answers`"
  case set.target_session {
    Some(_) ->
      "answers to question set " <> named(set) <> "; " <> hint <> "\n" <> body
    None ->
      answers_open(set, "")
      <> letter.enclosed(body)
      <> "\n("
      <> hint
      <> ")\n</answers>"
  }
}

fn format_answers_display(set: QuestionSet) -> String {
  let header =
    case set.title {
      "" -> "answered questions"
      t -> "answered " <> t
    }
    <> types.via_phrase(set.settled_via)
  let answers = option.unwrap(set.answers, dict.new())
  let lines =
    list.map(set.questions, fn(q) {
      let entry = dict.get(answers, q.id) |> result.unwrap(types.blank_answer())
      let value = case types.answer_summary(entry) {
        None -> "—"
        Some(text) -> text
      }
      "  " <> q.label <> ": " <> value <> note_line(entry)
    })
  header <> "\n" <> string.join(lines, "\n")
}

fn note_line(entry: AnswerEntry) -> String {
  case entry.note {
    "" -> ""
    note -> "\n    note: " <> note
  }
}

/// What the asking session reads when `set` is dismissed, framed as
/// `format_answers_for_model` frames answers.
pub fn format_dismissed_for_model(set: QuestionSet) -> String {
  let reason_line = case set.reason {
    "" -> "The recipient dismissed this question set without answering."
    r -> "The recipient dismissed this question set: " <> r
  }
  case set.target_session {
    Some(_) -> "question set " <> named(set) <> ":\n" <> reason_line
    None ->
      answers_open(set, " status=\"dismissed\"")
      <> letter.enclosed(reason_line)
      <> "\n</answers>"
  }
}

/// The `<answers>` tag that opens the person's settled set, ending in a
/// newline.
fn answers_open(set: QuestionSet, status: String) -> String {
  let title_attr = case set.title {
    "" -> ""
    t -> " title=\"" <> escape_attr(t) <> "\""
  }
  "<answers id=\""
  <> set.id
  <> "\""
  <> title_attr
  <> " from=\"user\""
  <> via_attr(set)
  <> status
  <> ">\n"
}

/// The set's id, and its title in quotes when it has one.
fn named(set: QuestionSet) -> String {
  case set.title {
    "" -> set.id
    t -> set.id <> " \"" <> string.replace(t, "\n", " ") <> "\""
  }
}

fn format_dismissed_display(set: QuestionSet) -> String {
  let base =
    case set.title {
      "" -> "dismissed questions"
      t -> "dismissed " <> t
    }
    <> types.via_phrase(set.settled_via)
  case set.reason {
    "" -> base
    r -> base <> ": " <> r
  }
}

fn format_request_for_agent(set: QuestionSet) -> String {
  let title_attr = case set.title {
    "" -> ""
    t -> " title=\"" <> escape_attr(t) <> "\""
  }
  let from_name = case set.asker_name {
    "" -> set.session
    n -> n
  }
  let mode = case set.blocking {
    True -> "blocking"
    False -> "async"
  }
  let items = list.map(set.questions, format_request_question)
  "<question-request id=\""
  <> set.id
  <> "\" from=\""
  <> escape_attr(from_name)
  <> "\" mode=\""
  <> mode
  <> "\""
  <> title_attr
  <> ">\n"
  <> string.join(items, "\n")
  <> "\n\nAnswer with `await questions.answer(\""
  <> set.id
  <> "\", {\"<id>\": <label | index | list | custom | None>})` (or `{\"selected\": [<label>], \"note\": <text>}` to add a note) or decline with `await questions.dismiss(\""
  <> set.id
  <> "\", reason=...)`. Unspecified questions are recorded as blank/skipped."
  <> "\n</question-request>"
}

fn format_request_question(question: Question) -> String {
  let kind = case question.options, question.multi {
    [], _ -> "free-text"
    _, True -> "multi-select"
    _, False -> "single-select"
  }
  let head = "- [" <> question.id <> "] (" <> kind <> ") " <> question.question
  case question.options {
    [] -> head
    opts -> {
      let opt_lines =
        list.index_map(opts, fn(opt, idx) {
          let rec = case list.contains(question.recommended, idx) {
            True -> " [recommended]"
            False -> ""
          }
          let desc = case opt.description {
            "" -> ""
            text -> " — " <> text
          }
          "    " <> int.to_string(idx) <> ". " <> opt.label <> rec <> desc
        })
      head <> "\n" <> string.join(opt_lines, "\n")
    }
  }
}

fn format_request_display(set: QuestionSet) -> String {
  let heading = case set.title {
    "" -> int.to_string(list.length(set.questions)) <> " structured questions"
    t -> t
  }
  let from_name = case set.asker_name {
    "" -> set.session
    n -> n
  }
  "question request from "
  <> from_name
  <> ": "
  <> heading
  <> " ("
  <> set.id
  <> ")"
}

/// ` via="discord"` when the person's client named itself.
fn via_attr(set: QuestionSet) -> String {
  case set.settled_via {
    "" -> ""
    via -> " via=\"" <> escape_attr(via) <> "\""
  }
}

fn escape_attr(text: String) -> String {
  text
  |> string.replace("\"", "&quot;")
  |> string.replace("\n", " ")
  |> letter.enclosed
}
