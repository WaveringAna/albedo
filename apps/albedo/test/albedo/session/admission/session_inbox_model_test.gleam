//// Session inbox selection, edit holds, withdrawal, queue drop, and commit
//// settlement against a reference model over a shared in-memory SQLite store.
////
//// Defects: delivered and dropped sets overlapping; duplicate posting reviving
//// a delivered or dropped row; a held row failing to block itself or rows
//// behind it; a successful edit moving queue position or leaving a hold
//// active; a failed edit dropping a hold; a stale hold deadline releasing a
//// renewed hold; queue drop removing active submissions; an `Alone` opening
//// sharing its turn or accepting steering; `NextTurn` starting a turn alone;
//// a failed commit losing surviving rows; or a withdrawn row reaching the
//// transcript. The rules live in `turn.gleam`, `inbox.gleam`, `mail.gleam`,
//// `session_queue.gleam`, `session_turn.gleam`, and `session_worker.gleam`.

import albedo/platform/refusal
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/operations
import albedo/records/storage/sessions/family
import albedo/records/storage/submission.{
  type Queued, type Submission, Queued, Submission,
}
import albedo/records/turn
import albedo/runtime/services/core_store
import albedo/session/work/session_submission
import albedo/support/store_fixture
import albedo_clock
import albedo_model as types
import albedo_process
import albedo_property
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

type InputKind {
  Chat
  Acp
  MailMessage
  MailWebhook
  JobWake
  Note
  Shell
}

type Op {
  Admit(slot: Int, kind: InputKind)
  Hold(slot: Int)
  Edit(slot: Int, valid: Bool)
  Release(slot: Int)
  ExpireHold(slot: Int, stale: Bool)
  Withdraw(slot: Int)
  QueueDrop(slots: List(Int))
  BeginOpening
  CommitOpening(fail_commit: Bool)
  BeginSteering
  CommitSteering(fail_commit: Bool)
  FinishRun
}

type Row {
  Row(
    id: String,
    kind: InputKind,
    text: String,
    mail_kind: mail_value.Kind,
    delivery: mail_value.Delivery,
    has_payload: Bool,
    has_operation: Bool,
  )
}

type ActiveRun {
  OpeningPending(
    run_id: String,
    ids: List(String),
    submissions: List(Submission),
    exclusive: Bool,
  )
  Opened(
    run_id: String,
    active_ids: List(String),
    exclusive: Bool,
    pending_steering: Option(#(List(String), List(Submission))),
  )
}

type Model {
  Model(
    waiting: List(Row),
    held: Dict(String, Int),
    stale_deadlines: Dict(String, Int),
    clock: Int,
    run: Option(ActiveRun),
    delivered: Set(String),
    delivered_texts: Dict(String, String),
    dropped: Set(String),
    used: Set(String),
    op_delivery: Dict(String, operations.Delivery),
    op_kind: Dict(String, InputKind),
    committed_entries: Int,
    run_seq: Int,
  )
}

fn empty_model() -> Model {
  Model(
    waiting: [],
    held: dict.new(),
    stale_deadlines: dict.new(),
    clock: 10,
    run: None,
    delivered: set.new(),
    delivered_texts: dict.new(),
    dropped: set.new(),
    used: set.new(),
    op_delivery: dict.new(),
    op_kind: dict.new(),
    committed_entries: 0,
    run_seq: 0,
  )
}

fn kind_gen() -> Generator(InputKind) {
  qcheck.from_weighted_generators(#(4, qcheck.return(Chat)), [
    #(2, qcheck.return(Acp)),
    #(2, qcheck.return(MailMessage)),
    #(2, qcheck.return(MailWebhook)),
    #(2, qcheck.return(JobWake)),
    #(2, qcheck.return(Note)),
    #(2, qcheck.return(Shell)),
  ])
}

fn ops_gen() -> Generator(List(Op)) {
  let slot = qcheck.bounded_int(0, 7)
  let slots = qcheck.generic_list(slot, qcheck.bounded_int(1, 3))
  albedo_property.sequence(
    [
      #(8, qcheck.map2(slot, kind_gen(), Admit)),
      #(3, qcheck.map(slot, Hold)),
      #(3, qcheck.map2(slot, qcheck.bool(), Edit)),
      #(2, qcheck.map(slot, Release)),
      #(3, qcheck.map2(slot, qcheck.bool(), ExpireHold)),
      #(3, qcheck.map(slot, Withdraw)),
      #(3, qcheck.map(slots, QueueDrop)),
      #(4, qcheck.return(BeginOpening)),
      #(4, qcheck.map(qcheck.bool(), CommitOpening)),
      #(3, qcheck.return(BeginSteering)),
      #(3, qcheck.map(qcheck.bool(), CommitSteering)),
      #(2, qcheck.return(FinishRun)),
    ],
    6,
    28,
  )
}

fn slot_uuid(case_seq: Int, now: Int, slot: Int) -> String {
  let stamp = string.pad_start(string.lowercase(int.to_base16(now)), 12, "0")
  let tail =
    string.pad_start(string.lowercase(int.to_base16(case_seq)), 12, "0")
  let slot_hex = string.pad_start(string.lowercase(int.to_base16(slot)), 3, "0")
  string.slice(stamp, 0, 8)
  <> "-"
  <> string.slice(stamp, 8, 4)
  <> "-7"
  <> slot_hex
  <> "-8000-"
  <> tail
}

fn row_spec(id: String, kind: InputKind, text: String) -> Row {
  let #(mail_kind, delivery, has_payload, has_operation) = case kind {
    Chat -> #(
      submission.kind(submission.Chat),
      submission.delivery(submission.Chat),
      True,
      True,
    )
    Acp -> #(
      submission.kind(submission.Acp),
      submission.delivery(submission.Acp),
      True,
      True,
    )
    MailMessage -> #(
      submission.kind(submission.Mail(id, mail_value.Message)),
      submission.delivery(submission.Mail(id, mail_value.Message)),
      False,
      False,
    )
    MailWebhook -> #(
      submission.kind(submission.Mail(id, mail_value.Webhook)),
      submission.delivery(submission.Mail(id, mail_value.Webhook)),
      False,
      False,
    )
    JobWake -> #(
      submission.kind(submission.JobWake),
      submission.delivery(submission.JobWake),
      False,
      False,
    )
    Note -> #(
      submission.kind(submission.Note("ext")),
      submission.delivery(submission.Note("ext")),
      False,
      False,
    )
    Shell -> #(
      submission.kind(submission.Shell(id)),
      submission.delivery(submission.Shell(id)),
      False,
      False,
    )
  }
  Row(id, kind, text, mail_kind, delivery, has_payload, has_operation)
}

fn delivery_starts(delivery: mail_value.Delivery) -> Bool {
  case delivery {
    mail_value.Steer | mail_value.AfterTurn | mail_value.Alone -> True
    mail_value.NextTurn | mail_value.Attach -> False
  }
}

fn taken_ids(run: Option(ActiveRun)) -> List(String) {
  case run {
    None -> []
    Some(OpeningPending(_, ids, _, _)) -> ids
    Some(Opened(_, active_ids, _, None)) -> active_ids
    Some(Opened(_, active_ids, _, Some(#(steering_ids, _)))) ->
      list.append(active_ids, steering_ids)
  }
}

fn model_visible(model: Model) -> List(Row) {
  let taken = taken_ids(model.run)
  model.waiting
  |> list.filter(fn(row) { !list.contains(taken, row.id) })
  |> list.take_while(fn(row) { !dict.has_key(model.held, row.id) })
}

fn expected_opening_ids(visible: List(Row)) -> List(String) {
  let taken = case visible {
    [Row(delivery: mail_value.Alone, ..) as first, ..] -> [first]
    _ -> list.take_while(visible, fn(row) { row.delivery != mail_value.Alone })
  }
  let has_starter = list.any(taken, fn(row) { delivery_starts(row.delivery) })
  let first_starter =
    list.find(visible, fn(row) { delivery_starts(row.delivery) })
  let selected = case has_starter, first_starter {
    False, Ok(Row(delivery: mail_value.Alone, ..) as alone) -> [alone]
    False, Ok(starter) -> list.append(taken, [starter])
    _, _ -> taken
  }
  let #(starting, along) =
    list.partition(selected, fn(row) { delivery_starts(row.delivery) })
  list.append(along, starting) |> list.map(fn(row) { row.id })
}

fn expected_steering_ids(visible: List(Row), exclusive: Bool) -> List(String) {
  case exclusive {
    True -> []
    False ->
      visible
      |> list.filter(fn(row) {
        case row.delivery {
          mail_value.Steer | mail_value.NextTurn | mail_value.Attach -> True
          mail_value.AfterTurn | mail_value.Alone -> False
        }
      })
      |> list.map(fn(row) { row.id })
  }
}

fn payload_submission(id: String, kind: InputKind, text: String) -> Submission {
  let source = case kind {
    Acp -> submission.Acp
    _ -> submission.Chat
  }
  Submission(
    display: text,
    text: text,
    client_id: "model",
    source: source,
    images: [],
    submission_id: Some(id),
    operation_id: Some(id),
    title_text: None,
    files: [],
    skill: None,
  )
}

fn op_request(
  session: String,
  id: String,
  kind: InputKind,
) -> operations.Request {
  let #(op_kind, fp) = case kind {
    Acp -> #(operations.AcpPrompt, "fp-acp")
    _ -> #(operations.Message, "fp-chat")
  }
  operations.Request(id, fp, op_kind, session, Some("model"))
}

fn apply_op(
  db: store.Store,
  session: String,
  case_seq: Int,
  now: Int,
  model: Model,
  op: Op,
  step: Int,
) -> Model {
  let id_for = fn(slot) { slot_uuid(case_seq, now, slot) }
  case op {
    Admit(slot, kind) ->
      apply_admit(db, session, model, id_for(slot), kind, step)
    Hold(slot) -> apply_hold(db, session, now, model, id_for(slot))
    Edit(slot, valid) ->
      apply_edit(db, session, model, id_for(slot), valid, step)
    Release(slot) -> apply_release(db, session, model, id_for(slot))
    ExpireHold(slot, stale) ->
      apply_expire_hold(db, session, model, id_for(slot), stale)
    Withdraw(slot) -> apply_withdraw(db, session, model, id_for(slot))
    QueueDrop(slots) ->
      apply_queue_drop(db, session, model, list.map(slots, id_for))
    BeginOpening -> apply_begin_opening(db, session, model)
    CommitOpening(fail) -> apply_commit_opening(db, session, model, fail)
    BeginSteering -> apply_begin_steering(db, session, model)
    CommitSteering(fail) -> apply_commit_steering(db, session, model, fail)
    FinishRun -> apply_finish_run(model)
  }
}

fn apply_admit(
  db: store.Store,
  session: String,
  model: Model,
  id: String,
  kind: InputKind,
  step: Int,
) -> Model {
  let text = "msg:" <> id <> ":s" <> int.to_string(step)
  let row = row_spec(id, kind, text)
  let already_used = set.contains(model.used, id)
  case kind {
    Chat | Acp -> admit_operation_row(db, session, model, row, already_used)
    Shell -> admit_shell_row(db, session, model, row, already_used)
    _ -> admit_input_row(db, session, model, row, already_used)
  }
}

fn admit_operation_row(
  db: store.Store,
  session: String,
  model: Model,
  row: Row,
  already_used: Bool,
) -> Model {
  let req = op_request(session, row.id, row.kind)
  let sub = payload_submission(row.id, row.kind, row.text)
  let outcome =
    store.query(db, fn(conn) {
      store.transaction_with(conn, refusal.Unavailable, fn() {
        operations.admit_pending_in(
          conn,
          req,
          fn(conn) {
            case inbox.insert(conn, session, "you", sub) {
              Ok(True) -> Ok(Nil)
              Ok(False) -> Error(refusal.QueueFull)
              Error(err) -> Error(refusal.Unavailable(err))
            }
          },
          202,
          "{}",
        )
      })
    })
  case already_used, dict.get(model.op_kind, row.id) {
    False, _ -> {
      let assert Ok(receipt) = outcome
      assert receipt.delivery == Some(operations.Awaiting)
      Model(
        ..model,
        waiting: list.append(model.waiting, [row]),
        used: set.insert(model.used, row.id),
        op_delivery: dict.insert(model.op_delivery, row.id, operations.Awaiting),
        op_kind: dict.insert(model.op_kind, row.id, row.kind),
      )
    }
    True, Ok(prev_kind) if prev_kind == row.kind -> {
      let assert Ok(receipt) = outcome
      let assert Ok(expected_delivery) = dict.get(model.op_delivery, row.id)
      assert receipt.delivery == Some(expected_delivery)
      model
    }
    True, Ok(_) -> {
      assert outcome == Error(refusal.IdConflict)
      model
    }
    True, Error(Nil) -> {
      // Previously used by a non-operation mail row: UNIQUE constraint rejects.
      let assert Error(refusal.Unavailable(_)) = outcome
      model
    }
  }
}

fn admit_shell_row(
  db: store.Store,
  session: String,
  model: Model,
  row: Row,
  already_used: Bool,
) -> Model {
  let posted = case already_used {
    False -> {
      let assert Ok(#(cmd, True)) =
        shell_commands.admit(db, session, row.id, row.text, fn(_) { Ok(Nil) })
      let assert Ok(finished) =
        shell_commands.finish(
          db,
          session,
          cmd.id,
          shell_commands.Completed,
          Some(0),
          None,
        )
      mail.post_input(db, shell_commands.receipt(session, finished))
    }
    True ->
      mail.post_input(
        db,
        input.Input(
          session,
          input.Person,
          row.mail_kind,
          row.text,
          row.text,
          row.delivery,
          input.Once(row.id),
        ),
      )
  }
  assert posted == Ok(!already_used)
  case already_used {
    True -> model
    False ->
      Model(
        ..model,
        waiting: list.append(model.waiting, [row]),
        used: set.insert(model.used, row.id),
      )
  }
}

fn admit_input_row(
  db: store.Store,
  session: String,
  model: Model,
  row: Row,
  already_used: Bool,
) -> Model {
  let from = case row.kind {
    MailMessage -> input.Agent("peer", "peer")
    MailWebhook -> input.Outside("hook")
    JobWake -> input.Daemon("jobs")
    _ -> input.Daemon("ext")
  }
  let posted =
    mail.post_input(
      db,
      input.Input(
        session,
        from,
        row.mail_kind,
        row.text,
        row.text,
        row.delivery,
        input.Once(row.id),
      ),
    )
  assert posted == Ok(!already_used)
  case already_used {
    True -> model
    False ->
      Model(
        ..model,
        waiting: list.append(model.waiting, [row]),
        used: set.insert(model.used, row.id),
      )
  }
}

fn check_waiting_editable(
  db: store.Store,
  session: String,
  taken: List(String),
  id: String,
) -> Result(Nil, refusal.Refusal) {
  let assert Ok(rows) = inbox.waiting(db, session, taken, False)
  case list.find(rows, fn(row) { row.id == id }) {
    Ok(Queued(kind: mail_value.Input(mail_value.Typed), ..)) -> Ok(Nil)
    Ok(_) -> Error(refusal.InputNotEditable)
    Error(Nil) -> Error(refusal.InputNotWaiting)
  }
}

fn model_waiting_editable(
  model: Model,
  id: String,
) -> Result(Nil, refusal.Refusal) {
  let taken = taken_ids(model.run)
  let available =
    list.filter(model.waiting, fn(row) { !list.contains(taken, row.id) })
  case list.find(available, fn(row) { row.id == id }) {
    Ok(Row(kind: Chat, ..)) -> Ok(Nil)
    Ok(_) -> Error(refusal.InputNotEditable)
    Error(Nil) -> Error(refusal.InputNotWaiting)
  }
}

fn apply_hold(
  db: store.Store,
  session: String,
  now: Int,
  model: Model,
  id: String,
) -> Model {
  let actual = check_waiting_editable(db, session, taken_ids(model.run), id)
  let expected = model_waiting_editable(model, id)
  assert actual == expected
  case actual {
    Error(_) -> model
    Ok(Nil) -> {
      let next_clock = model.clock + 1
      let assert Ok(Nil) = mail.hold(db, session, id, now + 60_000)
      let stale = case dict.get(model.held, id) {
        Ok(previous) -> dict.insert(model.stale_deadlines, id, previous)
        Error(Nil) -> model.stale_deadlines
      }
      Model(
        ..model,
        clock: next_clock,
        held: dict.insert(model.held, id, next_clock),
        stale_deadlines: stale,
      )
    }
  }
}

fn apply_edit(
  db: store.Store,
  session: String,
  model: Model,
  id: String,
  valid: Bool,
  step: Int,
) -> Model {
  let actual_check =
    check_waiting_editable(db, session, taken_ids(model.run), id)
  let expected_check = model_waiting_editable(model, id)
  assert actual_check == expected_check
  let edited_text = case valid {
    True -> "edit:" <> id <> ":s" <> int.to_string(step)
    False -> "   "
  }
  let sub = payload_submission(id, Chat, edited_text)
  case actual_check {
    Error(refusal.InputNotWaiting) | Error(refusal.InputNotEditable) -> {
      // Mirrors session_queue.edit_input_in: releases any lingering hold.
      let assert Ok(Nil) = mail.release_hold(db, session, id)
      Model(..model, held: dict.delete(model.held, id))
    }
    Error(_) -> model
    Ok(Nil) ->
      case valid {
        False -> {
          // Failed edit preserves existing hold and leaves row unchanged.
          let assert Error(_) = inbox.replace(db, session, sub)
          model
        }
        True -> {
          let assert Ok(True) = inbox.replace(db, session, sub)
          let assert Ok(Nil) = mail.release_hold(db, session, id)
          let waiting =
            list.map(model.waiting, fn(row) {
              case row.id == id {
                True -> Row(..row, text: edited_text)
                False -> row
              }
            })
          Model(..model, waiting: waiting, held: dict.delete(model.held, id))
        }
      }
  }
}

fn apply_release(
  db: store.Store,
  session: String,
  model: Model,
  id: String,
) -> Model {
  let assert Ok(Nil) = mail.release_hold(db, session, id)
  Model(..model, held: dict.delete(model.held, id))
}

fn apply_expire_hold(
  db: store.Store,
  session: String,
  model: Model,
  id: String,
  stale: Bool,
) -> Model {
  let deadline = case stale, dict.get(model.held, id) {
    True, Ok(current) ->
      dict.get(model.stale_deadlines, id) |> result.unwrap(current - 1)
    True, Error(Nil) -> 0
    False, Ok(current) -> current
    False, Error(Nil) -> 0
  }
  case dict.get(model.held, id) {
    Ok(current) if current == deadline -> {
      let assert Ok(Nil) = mail.release_hold(db, session, id)
      Model(..model, held: dict.delete(model.held, id))
    }
    _ -> model
  }
}

fn apply_withdraw(
  db: store.Store,
  session: String,
  model: Model,
  id: String,
) -> Model {
  let assert Ok(withdrawn) = mail.withdraw(db, session, id)
  let can_withdraw =
    list.any(model.waiting, fn(row) { row.id == id && !row.has_payload })
  assert withdrawn == can_withdraw
  case withdrawn {
    False -> model
    True ->
      Model(
        ..model,
        waiting: list.filter(model.waiting, fn(row) { row.id != id }),
        dropped: set.insert(model.dropped, id),
        held: dict.delete(model.held, id),
      )
  }
}

fn apply_queue_drop(
  db: store.Store,
  session: String,
  model: Model,
  ids: List(String),
) -> Model {
  let taken = taken_ids(model.run)
  let eligible =
    list.unique(ids)
    |> list.filter(fn(id) { !list.contains(taken, id) })
  let assert Ok(waiting) = mail.still_waiting(db, session, eligible)
  let assert Ok(Nil) = operations.cancel_inputs(db, session, waiting)
  let assert Ok(_) = store.query(db, mail.drop_in(_, session, waiting))
  let expected_dropped =
    list.filter(model.waiting, fn(row) {
      list.contains(eligible, row.id) && !list.contains(taken, row.id)
    })
    |> list.map(fn(row) { row.id })
  assert set.from_list(waiting) == set.from_list(expected_dropped)
  // No taken submission may ever be dropped.
  assert list.all(taken, fn(id) { !list.contains(waiting, id) })
  let dropped_set = set.from_list(expected_dropped)
  let op_delivery =
    list.fold(expected_dropped, model.op_delivery, fn(acc, id) {
      case dict.has_key(acc, id) {
        True -> dict.insert(acc, id, operations.Cancelled)
        False -> acc
      }
    })
  Model(
    ..model,
    waiting: list.filter(model.waiting, fn(row) {
      !set.contains(dropped_set, row.id)
    }),
    dropped: set.union(model.dropped, dropped_set),
    held: list.fold(expected_dropped, model.held, dict.delete),
    op_delivery: op_delivery,
  )
}

fn apply_begin_opening(
  db: store.Store,
  session: String,
  model: Model,
) -> Model {
  use <- bool.guard(model.run != None, model)
  let visible_db = read_visible(db, session, [], model.held)
  let visible_model = model_visible(model)
  assert list.map(visible_db, fn(r) { r.id })
    == list.map(visible_model, fn(r) { r.id })
  let starts_db = turn.starts_turn(visible_db)
  let starts_model =
    list.any(visible_model, fn(row) { delivery_starts(row.delivery) })
  assert starts_db == starts_model
  case starts_db {
    False -> model
    True -> {
      let opened = turn.opening(visible_db)
      let ids = list.map(opened, fn(row) { row.id })
      assert ids == expected_opening_ids(visible_model)
      let exclusive =
        list.any(opened, fn(row) { row.delivery == mail_value.Alone })
      assert !exclusive || list.length(opened) == 1
      let assert Ok(submissions) = inbox.take(db, session, ids)
      assert turn.letters(submissions) == ids
      let next_run = model.run_seq + 1
      let run_id = session <> "-run-" <> int.to_string(next_run)
      Model(
        ..model,
        run: Some(OpeningPending(run_id, ids, submissions, exclusive)),
        run_seq: next_run,
      )
    }
  }
}

fn apply_commit_opening(
  db: store.Store,
  session: String,
  model: Model,
  fail_commit: Bool,
) -> Model {
  case model.run {
    Some(OpeningPending(run_id, ids, submissions, exclusive)) -> {
      let any_dropped = list.any(ids, set.contains(model.dropped, _))
      let outcome = commit_batch(db, session, run_id, submissions, fail_commit)
      case fail_commit || any_dropped {
        True -> {
          let assert Error(_) = outcome
          // Surviving rows stay waiting and eligible for retry.
          Model(..model, run: None)
        }
        False -> {
          let assert Ok(_) = outcome
          let delivered_set = set.from_list(ids)
          let delivered_texts =
            list.fold(ids, model.delivered_texts, fn(acc, id) {
              let assert Ok(row) =
                list.find(model.waiting, fn(r) { r.id == id })
              dict.insert(acc, id, row.text)
            })
          let op_delivery =
            list.fold(ids, model.op_delivery, fn(acc, id) {
              case dict.has_key(acc, id) {
                True -> dict.insert(acc, id, operations.Committed)
                False -> acc
              }
            })
          Model(
            ..model,
            waiting: list.filter(model.waiting, fn(row) {
              !set.contains(delivered_set, row.id)
            }),
            delivered: set.union(model.delivered, delivered_set),
            delivered_texts: delivered_texts,
            op_delivery: op_delivery,
            committed_entries: model.committed_entries + list.length(ids),
            run: Some(Opened(run_id, ids, exclusive, None)),
          )
        }
      }
    }
    _ -> model
  }
}

fn apply_begin_steering(
  db: store.Store,
  session: String,
  model: Model,
) -> Model {
  case model.run {
    Some(Opened(run_id, active_ids, exclusive, None)) -> {
      let visible_db = read_visible(db, session, active_ids, model.held)
      let visible_model = model_visible(model)
      let picked = turn.steering(visible_db, exclusive)
      assert picked == expected_steering_ids(visible_model, exclusive)
      assert !exclusive || picked == []
      case picked {
        [] -> model
        ids -> {
          let assert Ok(submissions) = inbox.take(db, session, ids)
          assert turn.letters(submissions) == ids
          Model(
            ..model,
            run: Some(Opened(
              run_id,
              active_ids,
              exclusive,
              Some(#(ids, submissions)),
            )),
          )
        }
      }
    }
    _ -> model
  }
}

fn apply_commit_steering(
  db: store.Store,
  session: String,
  model: Model,
  fail_commit: Bool,
) -> Model {
  case model.run {
    Some(Opened(run_id, active_ids, exclusive, Some(#(ids, submissions)))) -> {
      let assert Ok(dropped_now) = mail.dropped(db, session, ids)
      let expected_dropped = list.filter(ids, set.contains(model.dropped, _))
      assert set.from_list(dropped_now) == set.from_list(expected_dropped)
      let kept = turn.without_letters(submissions, dropped_now)
      let kept_ids = turn.letters(kept)
      case kept {
        [] ->
          // All taken steering rows were withdrawn: empty surviving batch is
          // a clean no-op without failing the turn.
          Model(..model, run: Some(Opened(run_id, active_ids, exclusive, None)))
        _ -> {
          let outcome = commit_batch(db, session, run_id, kept, fail_commit)
          case fail_commit {
            True -> {
              let assert Error(_) = outcome
              // Surviving rows remain waiting and eligible for retry.
              Model(
                ..model,
                run: Some(Opened(run_id, active_ids, exclusive, None)),
              )
            }
            False -> {
              let assert Ok(_) = outcome
              let delivered_set = set.from_list(kept_ids)
              let delivered_texts =
                list.fold(kept_ids, model.delivered_texts, fn(acc, id) {
                  let assert Ok(row) =
                    list.find(model.waiting, fn(r) { r.id == id })
                  dict.insert(acc, id, row.text)
                })
              let op_delivery =
                list.fold(kept_ids, model.op_delivery, fn(acc, id) {
                  case dict.has_key(acc, id) {
                    True -> dict.insert(acc, id, operations.Committed)
                    False -> acc
                  }
                })
              Model(
                ..model,
                waiting: list.filter(model.waiting, fn(row) {
                  !set.contains(delivered_set, row.id)
                }),
                delivered: set.union(model.delivered, delivered_set),
                delivered_texts: delivered_texts,
                op_delivery: op_delivery,
                committed_entries: model.committed_entries
                  + list.length(kept_ids),
                run: Some(Opened(
                  run_id,
                  list.append(active_ids, kept_ids),
                  exclusive,
                  None,
                )),
              )
            }
          }
        }
      }
    }
    _ -> model
  }
}

fn apply_finish_run(model: Model) -> Model {
  case model.run {
    Some(Opened(_, _, _, None)) -> Model(..model, run: None)
    _ -> model
  }
}

fn commit_batch(
  db: store.Store,
  session: String,
  run_id: String,
  submissions: List(Submission),
  fail_commit: Bool,
) -> Result(Int, String) {
  case fail_commit {
    True -> {
      let assert Ok(_) =
        store_fixture.write(
          db,
          "CREATE TRIGGER fail_inbox_delivery BEFORE UPDATE OF delivered_at ON mail BEGIN SELECT RAISE(ABORT, 'injected commit failure'); END",
          [],
        )
      let outcome = do_commit(db, session, run_id, submissions)
      let assert Ok(_) =
        store_fixture.write(db, "DROP TRIGGER fail_inbox_delivery", [])
      outcome
    }
    False -> do_commit(db, session, run_id, submissions)
  }
}

fn do_commit(
  db: store.Store,
  session: String,
  run_id: String,
  submissions: List(Submission),
) -> Result(Int, String) {
  conversation.commit_operations(
    db,
    session,
    session_submission.inputs(submissions),
    session_info.Model,
    Some("scripted"),
    turn.letters(submissions),
    session_submission.commits(submissions, 0),
    session_submission.shells(submissions, 0),
    session_submission.kinds(submissions, 0),
    run_id,
    "/tmp",
    [],
  )
  |> result.map(fn(committed) { committed.0 })
}

fn read_visible(
  db: store.Store,
  session: String,
  taken: List(String),
  held: Dict(String, Int),
) -> List(Queued) {
  let assert Ok(rows) = inbox.waiting(db, session, taken, False)
  list.take_while(rows, fn(row) { !dict.has_key(held, row.id) })
}

fn check_invariants(
  db: store.Store,
  session: String,
  now: Int,
  model: Model,
) -> Nil {
  // 1. Delivered and dropped sets are disjoint.
  assert set.is_disjoint(model.delivered, model.dropped)
  let waiting_ids = list.map(model.waiting, fn(row) { row.id })
  let waiting_set = set.from_list(waiting_ids)
  // 2. Waiting rows are disjoint from delivered and dropped rows.
  assert set.is_disjoint(waiting_set, model.delivered)
  assert set.is_disjoint(waiting_set, model.dropped)
  // Queue order and payloads match the store.
  let assert Ok(queued_rows) = mail.queued(db, session)
  assert list.map(queued_rows, fn(row) { row.letter.id }) == waiting_ids
  assert list.map(queued_rows, fn(row) {
      case row.letter.kind {
        mail_value.Input(mail_value.Shelled) -> row.display
        _ -> Some(row.letter.body)
      }
    })
    == list.map(model.waiting, fn(row) { Some(row.text) })
  let all_used = set.to_list(model.used)
  let assert Ok(db_dropped) = mail.dropped(db, session, all_used)
  assert set.from_list(db_dropped) == model.dropped
  // 3 & 5. Active holds in store match model holds; held rows block reading
  // themselves and every row behind them.
  let assert Ok(db_holds) = mail.active_holds(db, session, now)
  let expected_holds =
    dict.keys(model.held)
    |> list.filter(set.contains(waiting_set, _))
    |> set.from_list
  assert set.from_list(list.map(db_holds, fn(entry) { entry.0 }))
    == expected_holds
  let visible = read_visible(db, session, taken_ids(model.run), model.held)
  assert list.map(visible, fn(r) { r.id })
    == list.map(model_visible(model), fn(r) { r.id })
  assert list.all(visible, fn(r) { !dict.has_key(model.held, r.id) })
  // 8. NextTurn (and Attach) rows never start a turn by themselves.
  let has_starter = list.any(visible, fn(row) { delivery_starts(row.delivery) })
  assert turn.starts_turn(visible) == has_starter
  // Operation delivery receipts match the model.
  dict.each(model.op_delivery, fn(id, expected) {
    let assert Ok(Some(receipt)) = operations.lookup(db, id)
    assert receipt.delivery == Some(expected)
  })
  // 10. Withdrawn/dropped rows never reach the transcript; delivered rows do.
  let assert Ok(entries) = conversation.load_entries(db, session)
  assert list.length(entries) == model.committed_entries
  let texts =
    list.map(entries, fn(entry) {
      case entry.input {
        types.User(text) -> text
        other -> string.inspect(other)
      }
    })
  set.each(model.dropped, fn(id) {
    assert !list.any(texts, string.contains(_, id))
  })
  dict.each(model.delivered_texts, fn(id, committed_text) {
    assert list.any(texts, string.contains(_, committed_text))
      || list.any(texts, string.contains(_, id))
  })
}

fn create_session(db: store.Store, id: String) -> Nil {
  let info =
    session_info.Info(
      id,
      "model session",
      "/tmp",
      "scripted",
      "scripted-model",
      types.Responses,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let assert Ok(Nil) = conversation.create(db, info)
  Nil
}

pub fn session_inbox_selection_and_settlement_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(db)
  let assert Ok(Nil) = family.initialise(db)
  let now = albedo_clock.system_ms()
  {
    use ops <- albedo_property.run(150, ops_gen())
    let case_seq = albedo_process.unique_positive_integer()
    let session = "m-" <> int.to_string(case_seq)
    create_session(db, session)
    let _ =
      list.index_fold(ops, empty_model(), fn(model, op, step) {
        let next = apply_op(db, session, case_seq, now, model, op, step)
        check_invariants(db, session, now, next)
        next
      })
    Nil
  }
  assert store.close(db) == Ok(Nil)
}

pub fn opening_reaches_starter_beyond_accompanying_batch_test() -> Nil {
  let starter_gen =
    qcheck.from_generators(qcheck.return(mail_value.Steer), [
      qcheck.return(mail_value.AfterTurn),
      qcheck.return(mail_value.Alone),
    ])
  let gen =
    qcheck.tuple3(
      qcheck.bounded_int(65, 75),
      starter_gen,
      qcheck.bounded_int(0, 4),
    )
  use #(prefix_count, starter_delivery, trailing_count) <- albedo_property.run(
    100,
    gen,
  )
  let prefix =
    list.repeat(Nil, prefix_count)
    |> list.index_map(fn(_, i) {
      let delivery = case i % 2 == 0 {
        True -> mail_value.NextTurn
        False -> mail_value.Attach
      }
      Queued("a" <> int.to_string(i), mail_value.Note, delivery, 10, 0, None)
    })
  // Accompanying rows alone never start a turn.
  assert !turn.starts_turn(prefix)
  let starter =
    Queued("starter", mail_value.Message, starter_delivery, 10, 0, None)
  let trailing =
    list.repeat(Nil, trailing_count)
    |> list.index_map(fn(_, i) {
      Queued(
        "t" <> int.to_string(i),
        mail_value.Note,
        mail_value.NextTurn,
        10,
        0,
        None,
      )
    })
  let queue = list.flatten([prefix, [starter], trailing])
  assert turn.starts_turn(queue)
  let opened = turn.opening(queue)
  let ids = list.map(opened, fn(row) { row.id })
  case starter_delivery {
    mail_value.Alone -> {
      // Alone is exclusive even when >64 accompanying rows wait ahead of it.
      assert ids == ["starter"]
    }
    _ -> {
      // Reaches the starter past the 64-row batch bound, with the 64
      // accompanying rows placed ahead of the starter in queue order.
      let expected_prefix =
        list.take(prefix, 64) |> list.map(fn(row) { row.id })
      assert ids == list.append(expected_prefix, ["starter"])
    }
  }
}
