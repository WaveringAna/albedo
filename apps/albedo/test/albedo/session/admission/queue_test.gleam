//// A session's inbox queue: the order rows wait in (`inbox`, `mail`) and the
//// rows a turn or step takes from it (`turn.opening`, `turn.steering`).
////
//// Defects: a reorder or drop that loses, duplicates, or misplaces a row; a
//// dropped row that is still listed or taken; an edit lost; a batch past 64
//// rows or 32 MiB; a row read alone that shares its turn; a row skipped ahead
//// of another; ride-along rows read after what started the turn. The
//// end-to-end cases held a turn and drove the queue over HTTP. Here the queue
//// lives in an in-memory store and the rules are pure, so generated histories
//// run against a list model, and the batch rules are checked as the
//// properties their documentation states.

import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/records/storage/submission.{type Queued, Queued} as submitted
import albedo/records/turn
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_property
import albedo_sdk/letter as mail_value
import albedo_sdk/store
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import qcheck.{type Generator}

// The batch rules.

const batch_rows = 64

const batch_bytes = 33_554_432

fn delivery() -> Generator(mail_value.Delivery) {
  qcheck.from_weighted_generators(#(6, qcheck.return(mail_value.Steer)), [
    #(1, qcheck.return(mail_value.AfterTurn)),
    #(1, qcheck.return(mail_value.Alone)),
    #(2, qcheck.return(mail_value.NextTurn)),
    #(2, qcheck.return(mail_value.Attach)),
  ])
}

/// Queues long enough to pass 64 rows, with rows now and then large enough
/// to pass the byte bound within a few.
fn queued() -> Generator(List(Queued)) {
  let bytes =
    qcheck.from_weighted_generators(#(12, qcheck.bounded_int(0, 2000)), [
      #(1, qcheck.bounded_int(10_000_000, 40_000_000)),
    ])
  let row = qcheck.tuple2(delivery(), bytes)
  use rows <- qcheck.map(qcheck.generic_list(row, qcheck.bounded_int(0, 140)))
  list.index_map(rows, fn(row, index) {
    Queued(
      "r" <> int.to_string(index),
      mail_value.Message,
      row.0,
      row.1,
      0,
      None,
    )
  })
}

fn starts(row: Queued) -> Bool {
  case row.delivery {
    mail_value.Steer | mail_value.AfterTurn | mail_value.Alone -> True
    mail_value.NextTurn | mail_value.Attach -> False
  }
}

fn position(queue: List(Queued), id: String) -> Int {
  let assert Ok(#(_, index)) =
    list.index_map(queue, fn(row, index) { #(row.id, index) })
    |> list.find(fn(entry) { entry.0 == id })
  index
}

fn rows(queue: List(Queued), ids: List(String)) -> List(Queued) {
  list.map(ids, fn(id) {
    let assert Ok(row) = list.find(queue, fn(row) { row.id == id })
    row
  })
}

fn in_queue_order(queue: List(Queued), ids: List(String)) -> Bool {
  let positions = list.map(ids, position(queue, _))
  positions == list.sort(positions, int.compare)
}

/// Whether `batch` is as long a prefix of `candidates` as the bounds allow:
/// at least one row, at most 64, and at most 32 MiB unless it is one row.
fn bounded_prefix(batch: List(Queued), candidates: List(Queued)) -> Bool {
  let size = list.length(batch)
  let bytes = int.sum(list.map(batch, fn(row) { row.bytes }))
  let is_prefix = list.take(candidates, size) == batch
  let within = size <= batch_rows && { size <= 1 || bytes <= batch_bytes }
  let maximal = case list.drop(candidates, size) {
    [] -> True
    [next, ..] ->
      size == batch_rows || { size >= 1 && bytes + next.bytes > batch_bytes }
  }
  is_prefix && within && maximal
}

pub fn a_turn_opens_with_one_bounded_batch_test() -> Nil {
  use queue <- albedo_property.run(400, queued())
  let opened = turn.opening(queue)
  let ids = list.map(opened, fn(row) { row.id })
  assert list.unique(ids) == ids
  // Ride-alongs first, then what started the turn, each in queue order.
  let #(along, starting) = list.split_while(opened, fn(row) { !starts(row) })
  assert list.all(starting, starts)
  assert in_queue_order(queue, list.map(along, fn(row) { row.id }))
  assert in_queue_order(queue, list.map(starting, fn(row) { row.id }))
  let first_starter = list.find(queue, starts)
  case first_starter {
    // Nothing starts a turn: a resting session would not open one.
    Error(Nil) -> Nil
    Ok(starter) -> {
      // The first row that starts a turn is always read.
      assert list.contains(ids, starter.id)
      check_alone_starter(queue, starter, ids)
      check_bounded_batch(queue, opened, starter)
    }
  }
}

fn check_alone_starter(
  queue: List(Queued),
  starter: Queued,
  ids: List(String),
) -> Nil {
  case starter.delivery {
    // A row read alone takes its turn by itself, and what waits ahead
    // of it goes without it.
    mail_value.Alone ->
      case list.first(queue) {
        Ok(first) if first.delivery == mail_value.Alone ->
          check(ids == [first.id])
        _ -> {
          let ahead =
            list.take_while(queue, fn(row) { row.delivery != mail_value.Alone })
          case list.any(ahead, starts) {
            True -> Nil
            False -> check(ids == [starter.id])
          }
        }
      }
    _ -> Nil
  }
}

fn check_bounded_batch(
  queue: List(Queued),
  opened: List(Queued),
  starter: Queued,
) -> Nil {
  // Without a row read alone, the batch is the queue's bounded prefix
  // up to the first row read alone, plus the first starter when the
  // bounds cut it off.
  case list.any(opened, fn(row) { row.delivery == mail_value.Alone }) {
    True -> check(list.length(opened) == 1)
    False -> {
      let candidates =
        list.take_while(queue, fn(row) { row.delivery != mail_value.Alone })
      let in_order =
        list.sort(opened, fn(a, b) {
          int.compare(position(queue, a.id), position(queue, b.id))
        })
      // A bounded batch from the front of the candidates, then, only
      // when the batch holds no starter, the first starter. That starter
      // may be the very next candidate the bounds left out.
      let shared = list.length(common_prefix(in_order, candidates))
      let split = fn(size) {
        let batch = list.take(in_order, size)
        bounded_prefix(batch, candidates)
        && case list.drop(in_order, size) {
          [] -> True
          [extra] -> extra == starter && !list.any(batch, starts)
          _ -> False
        }
      }
      assert split(shared) || { shared > 0 && split(shared - 1) }
    }
  }
}

pub fn only_a_burst_delays_admission_and_the_oldest_event_caps_it_test() -> Nil {
  let cap = 7000
  let ages =
    qcheck.tuple2(qcheck.bounded_int(0, 9000), qcheck.bounded_int(1, cap))
  use #(age, quiet) <- albedo_property.run(100, ages)
  let now = 10_000
  let older =
    Queued("one", mail_value.Event, mail_value.Steer, 100, now - age, Some(now))
  let latest =
    Queued(
      "two",
      mail_value.Event,
      mail_value.AfterTurn,
      100,
      now,
      Some(now + quiet),
    )
  let note =
    Queued("note", mail_value.Note, mail_value.NextTurn, 100, now, None)
  let human =
    Queued(
      "chat",
      mail_value.Input(mail_value.Typed),
      mail_value.Steer,
      100,
      now,
      None,
    )
  let wait = turn.opening_delay(turn.opening([older, latest, note]), now, cap)
  assert wait == int.max(0, int.min(quiet, cap - age))
  assert turn.opening_delay(turn.opening([older, latest, human]), now, cap) == 0
  assert !turn.event_steers([latest, note, human])
  assert turn.event_steers([older, latest, note, human])
  Nil
}

fn common_prefix(a: List(Queued), b: List(Queued)) -> List(Queued) {
  case a, b {
    [x, ..a], [y, ..b] if x == y -> [x, ..common_prefix(a, b)]
    _, _ -> []
  }
}

pub fn a_running_turn_takes_steering_rows_in_bounded_batches_test() -> Nil {
  let generator = qcheck.tuple2(queued(), qcheck.bool())
  use #(queue, exclusive) <- albedo_property.run(400, generator)
  let ids = turn.steering(queue, exclusive)
  case exclusive {
    // A turn read alone is joined by nothing.
    True -> check(ids == [])
    False -> {
      let joining =
        list.filter(queue, fn(row) {
          case row.delivery {
            mail_value.Steer | mail_value.NextTurn | mail_value.Attach -> True
            mail_value.AfterTurn | mail_value.Alone -> False
          }
        })
      assert bounded_prefix(rows(queue, ids), joining)
    }
  }
}

/// A step with no result to carry what only rides along takes the rows that
/// would start a turn, and leaves the others waiting.
pub fn a_step_without_a_result_takes_only_rows_that_start_a_turn_test() -> Nil {
  let generator = qcheck.tuple2(queued(), qcheck.bool())
  use #(queue, exclusive) <- albedo_property.run(400, generator)
  let ids = turn.steering_starters(queue, exclusive)
  case exclusive {
    True -> check(ids == [])
    False -> {
      let starting =
        list.filter(queue, fn(row) { row.delivery == mail_value.Steer })
      assert bounded_prefix(rows(queue, ids), starting)
    }
  }
}

// The stored queue, against a list model.

type Op {
  Post(Int)
  PostFirst(Int)
  /// Number these ids first, in this order.
  Arrange(List(Int))
  Drop(List(Int))
  Edit(Int)
  /// A turn takes these rows.
  Take(List(Int))
}

/// Ids from a small domain, so ops hit posted, dropped, taken, and never
/// posted rows.
fn id() -> Generator(Int) {
  qcheck.bounded_int(0, 7)
}

fn op() -> Generator(Op) {
  let ids = qcheck.generic_list(id(), qcheck.bounded_int(0, 4))
  qcheck.from_weighted_generators(#(4, qcheck.map(id(), Post)), [
    #(1, qcheck.map(id(), PostFirst)),
    #(2, qcheck.map(ids, Arrange)),
    #(2, qcheck.map(ids, Drop)),
    #(1, qcheck.map(id(), Edit)),
    #(2, qcheck.map(ids, Take)),
  ])
}

fn key(session: String, id: Int) -> String {
  session <> "/input-" <> int.to_string(id)
}

fn submission(session: String, id: Int, text: String) -> submitted.Submission {
  submitted.Submission(
    text,
    text,
    "",
    submitted.Chat,
    [],
    Some(key(session, id)),
    None,
    None,
    [],
    None,
  )
}

/// A row waits in the model as its id and text. `used` holds every id ever
/// stored: an id is never stored twice.
type Model {
  Model(waiting: List(#(Int, String)), used: List(Int))
}

fn apply(
  db: store.Store,
  session: String,
  model: Model,
  op: Op,
  step: Int,
) -> Model {
  let text = "message " <> int.to_string(step)
  case op {
    Post(id) | PostFirst(id) -> post_message(db, session, model, op, id, text)
    Arrange(ids) -> {
      let ids = list.unique(ids)
      let assert Ok(Nil) =
        store.query(db, mail.arrange_in(
          _,
          session,
          list.map(ids, key(session, _)),
        ))
      let front =
        list.filter_map(ids, fn(id) {
          list.find(model.waiting, fn(row) { row.0 == id })
        })
      let rest =
        list.filter(model.waiting, fn(row) { !list.contains(ids, row.0) })
      Model(..model, waiting: list.append(front, rest))
    }
    Drop(ids) -> drop_messages(db, session, model, ids)
    Edit(id) -> edit_waiting(db, session, model, id, text)
    Take(ids) -> take_messages(db, session, model, ids)
  }
}

fn edit_waiting(
  db: store.Store,
  session: String,
  model: Model,
  id: Int,
  text: String,
) -> Model {
  let edited = "edited " <> text
  let assert Ok(replaced) =
    inbox.replace(db, session, submission(session, id, edited))
  let waits = list.any(model.waiting, fn(row) { row.0 == id })
  assert replaced == waits
  Model(
    ..model,
    waiting: list.map(model.waiting, fn(row) {
      case row.0 == id {
        True -> #(id, edited)
        False -> row
      }
    }),
  )
}

fn post_message(
  db: store.Store,
  session: String,
  model: Model,
  op: Op,
  id: Int,
  text: String,
) -> Model {
  let first = case op {
    PostFirst(_) -> True
    _ -> False
  }
  let posted = case first {
    True -> inbox.post_first(db, session, "you", submission(session, id, text))
    False -> inbox.post(db, session, "you", submission(session, id, text))
  }
  case list.contains(model.used, id) {
    // A key already stored is not stored again.
    True -> {
      let assert Error(_) = posted
      model
    }
    False -> {
      let assert Ok(_) = posted
      let waiting = case first {
        True -> [#(id, text), ..model.waiting]
        False -> list.append(model.waiting, [#(id, text)])
      }
      Model(waiting, [id, ..model.used])
    }
  }
}

fn drop_messages(
  db: store.Store,
  session: String,
  model: Model,
  ids: List(Int),
) -> Model {
  let ids = list.unique(ids)
  let assert Ok(dropped) =
    store.query(db, mail.drop_in(_, session, list.map(ids, key(session, _))))
  let expected =
    list.filter(ids, fn(id) { list.any(model.waiting, fn(r) { r.0 == id }) })
  assert dropped == list.map(expected, key(session, _))
  Model(
    ..model,
    waiting: list.filter(model.waiting, fn(row) { !list.contains(ids, row.0) }),
  )
}

fn take_messages(
  db: store.Store,
  session: String,
  model: Model,
  ids: List(Int),
) -> Model {
  let ids = list.unique(ids)
  let assert Ok(taken) = inbox.take(db, session, list.map(ids, key(session, _)))
  // The rows that still wait, in the order the caller named them.
  let expected =
    list.filter_map(ids, fn(id) {
      list.find(model.waiting, fn(row) { row.0 == id })
    })
  assert list.map(taken, fn(s) { #(s.submission_id, s.text) })
    == list.map(expected, fn(row) { #(Some(key(session, row.0)), row.1) })
  let assert Ok(Nil) =
    store.query(db, mail.receive(
      _,
      session,
      list.map(expected, fn(r) { key(session, r.0) }),
    ))
  Model(
    ..model,
    waiting: list.filter(model.waiting, fn(row) { !list.contains(ids, row.0) }),
  )
}

/// The cases share one store, each in a session of its own: preparing the
/// schema took most of a case's time, and under a loaded suite 150 fresh
/// stores outlasted eunit's limit.
/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn the_stored_queue_matches_a_list_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(db)
  let assert Ok(Nil) = family.initialise(db)
  let generator = qcheck.generic_list(op(), qcheck.bounded_int(0, 40))
  {
    use ops <- albedo_property.run(150, generator)
    let session = "s" <> int.to_string(unique_integer())
    let _ =
      list.index_fold(ops, Model([], []), fn(model, op, step) {
        let model = apply(db, session, model, op, step)
        let assert Ok(#(items, total)) = inbox.items(db, session, 3)
        assert total == list.length(model.waiting)
        assert list.map(items, fn(item) { item.id })
          == list.take(model.waiting, 3)
          |> list.map(fn(row) { key(session, row.0) })
        let assert Ok(all) = mail.queued(db, session)
        assert list.map(all, fn(row) { #(row.letter.id, row.display) })
          == list.map(model.waiting, fn(row) {
            #(key(session, row.0), Some(row.1))
          })
        model
      })
    Nil
  }
  assert store.close(db) == Ok(Nil)
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

fn check(holds: Bool) -> Nil {
  assert holds
}
