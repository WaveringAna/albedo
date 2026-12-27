//// The bounded subscriber queues behind collection streams
//// (`observation/bus_queues`), against a model of the contract in
//// docs/http-streams.md "Collection watch and overload".
////
//// Each subscriber holds at most 256 events and 1 MiB. Past either limit it
//// overflows: its queue is dropped and every later drain fails, so the stream
//// sends `overflow` and closes. Publication never waits for a reader and wakes
//// a subscriber at most once until it rearms. Activity and mail reach a
//// subscriber only for sessions in its filter; an invalidation adds the
//// sessions it names to every filter as it is published, and a refresh that
//// read the collection before that invalidation cannot replace the wider
//// filter.
////
//// The defects are a lost or duplicated event, an admission past a limit, a
//// queue that keeps growing after overflow, a second wake before the reader
//// rearms, a filter that drops an invalidated session's first events, and a
//// stale refresh that narrows the filter again. They used to be checked
//// through an inspected daemon with a stalled TCP reader, whose timing made
//// the check load-sensitive. The queues are ETS rows, so a private bus shows
//// them exactly, step by step, in process.

import albedo/platform/bus/bus_queues.{type Bus, type Subscription}
import albedo/records/storage/transcript/transcript_text
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/session/registry/session_collection
import albedo/support/store_fixture
import albedo_property
import albedo_property/poll
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}

const event_limit = 256

const byte_limit = 1_048_576

fn private_bus(name: String) -> Bus {
  bus_queues.private(
    atom.create("albedo_bus_" <> name),
    atom.create("albedo_bus_queues_" <> name),
  )
}

// ---- named regressions --------------------------------------------------------

/// A child's first activity and mail, published before the collection's
/// refresh lists it, must reach a subscriber whose filter was empty.
pub fn an_invalidated_session_is_admitted_before_the_filter_refreshes_test() -> Nil {
  let bus = private_bus("invalidated")
  let subscription =
    bus_queues.subscribe_filtered(bus, process.self(), fn() { Nil }, [])
  bus_queues.publish_invalidate(bus, "invalidate child", ["child"])
  bus_queues.publish_activity(bus, "child", "child activity")
  bus_queues.publish_activity(bus, "stranger", "stranger activity")
  bus_queues.publish_mail(bus, Some("stranger"), "child", "mail to child")
  bus_queues.publish_mail(bus, Some("stranger"), "other", "mail elsewhere")
  let drained = bus_queues.drain(subscription)
  bus_queues.unsubscribe(subscription)
  assert drained
    == Ok(#(["invalidate child", "child activity", "mail to child"], True))
}

/// The refresh's own order: it captures the revision, an invalidation names
/// a new session while it reads, and it then offers its stale membership.
pub fn a_stale_refresh_keeps_new_members_until_a_fresh_refresh_test() -> Nil {
  let bus = private_bus("stale_refresh")
  let subscription =
    bus_queues.subscribe_filtered(bus, process.self(), fn() { Nil }, ["old"])
  let revision = bus_queues.filter_revision(subscription)
  bus_queues.publish_invalidate(bus, "invalidate child", ["child"])
  bus_queues.set_filter(subscription, revision, ["old"])
  bus_queues.publish_activity(bus, "child", "child activity")
  bus_queues.publish_mail(bus, None, "child", "child mail")
  bus_queues.publish_activity(bus, "stranger", "unrelated")
  assert bus_queues.drain(subscription)
    == Ok(#(["invalidate child", "child activity", "child mail"], True))
  let fresh = bus_queues.filter_revision(subscription)
  bus_queues.set_filter(subscription, fresh, [])
  bus_queues.publish_activity(bus, "child", "removed activity")
  bus_queues.publish_mail(bus, None, "child", "removed mail")
  assert bus_queues.drain(subscription) == Ok(#([], False))
  bus_queues.unsubscribe(subscription)
  // A refresh finishing after the stream closed cannot recreate its queue.
  bus_queues.set_filter(subscription, fresh, ["child"])
  bus_queues.publish_activity(bus, "child", "after close")
  assert bus_queues.drain(subscription) == Ok(#([], False))
  assert !bus_queues.has_subscribers(bus)
}

/// The refresh reads membership in one query. Paging by rank would miss a
/// session that moved above the page cursor between two reads.
pub fn membership_keeps_a_session_that_moves_above_a_page_cursor_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "CREATE TABLE session_extensions(session TEXT NOT NULL,name TEXT NOT NULL,enabled INTEGER NOT NULL,PRIMARY KEY(session,name));",
        on: db,
      )
    })
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "WITH RECURSIVE numbers(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<205) INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at) SELECT printf('membership-%03d',n),'/membership','test','chat',1,1000-n FROM numbers",
        on: db,
      )
    })
  let filter =
    session_collection.Filter(
      parent: None,
      family: None,
      started_by: None,
      workspace: Some("/membership"),
      search: None,
      archived: None,
      acp: None,
      worktree: None,
      pinned: None,
      children: None,
      empty: None,
      frequent: False,
      include_ids: None,
      exclude_ids: [],
    )
  let assert Ok(session_collection.Page(next: Some(cursor), ..)) =
    session_collection.page(ledger, filter, None, 200)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "UPDATE sessions SET activity_at=2000,opens=1 WHERE id='membership-205'",
        on: db,
      )
    })
  let assert Ok(tail) =
    session_collection.page(ledger, filter, Some(cursor), 200)
  // The moved session is on neither page.
  assert list.length(tail.items) == 4
  let assert Ok(members) = session_collection.ids(ledger, filter)
  assert list.length(members) == 205
  assert list.contains(members, "membership-205")
  let assert Ok(frequent) =
    session_collection.ids(
      ledger,
      session_collection.Filter(..filter, frequent: True),
    )
  assert list.length(frequent) == 205

  // Exercise independent bound filters and the ID tie-breaker in both orders.
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "UPDATE sessions SET activity_at=500, opens=3 WHERE id IN ('membership-006','membership-007')",
        on: db,
      )
    })
  let combined =
    session_collection.Filter(
      ..filter,
      search: Some("membership-00"),
      archived: Some(False),
      acp: Some(False),
      include_ids: Some([
        "membership-006", "membership-007", "membership-008", "membership-099",
      ]),
      exclude_ids: ["membership-008"],
    )
  let assert Ok(matched) = session_collection.ids(ledger, combined)
  assert list.sort(matched, string.compare)
    == ["membership-006", "membership-007"]
  list.each([False, True], fn(frequent) {
    let combined = session_collection.Filter(..combined, frequent:)
    let assert Ok(session_collection.Page(items: [first], next: Some(key), ..)) =
      session_collection.page(ledger, combined, None, 1)
    assert first.info.id == "membership-006"
    let assert Ok(session_collection.Page(items: [last], next: None, ..)) =
      session_collection.page(ledger, combined, Some(key), 1)
    assert last.info.id == "membership-007"
  })
  assert store.close(ledger) == Ok(Nil)
}

/// The limits are exact: 256 events or 1 MiB fit, one more event or byte
/// overflows, and an overflowed queue never drains again.
pub fn a_queue_overflows_one_past_either_limit_test() -> Nil {
  let fill = fn(name, events) {
    let bus = private_bus(name)
    let subscription =
      bus_queues.subscribe_filtered(bus, process.self(), fn() { Nil }, ["s"])
    list.each(events, bus_queues.publish_activity(bus, "s", _))
    let drained = bus_queues.drain(subscription)
    bus_queues.unsubscribe(subscription)
    drained
  }
  let small = fn(count) { list.map(upto(1, count), event(_, 16)) }
  let assert Ok(#(fitted, False)) = fill("count_fits", small(event_limit))
  assert list.length(fitted) == event_limit
  assert fill("count_over", small(event_limit + 1)) == Error(Nil)
  let half = byte_limit / 2
  let assert Ok(#([_, _], False)) =
    fill("bytes_fit", [event(1, half), event(2, half)])
  assert fill("bytes_over", [event(1, half), event(2, half + 1)]) == Error(Nil)
  assert fill("oversize", [event(1, byte_limit + 1), event(2, 8)]) == Error(Nil)
}

/// A subscriber whose owner exits leaves no rows behind, and publication
/// after that reaches no one.
pub fn an_exited_owner_leaves_no_subscription_test() -> Nil {
  let bus = private_bus("owner_exit")
  let owner = process.spawn_unlinked(fn() { process.sleep_forever() })
  let subscription =
    bus_queues.subscribe_filtered(bus, owner, fn() { Nil }, ["s"])
  bus_queues.publish_activity(bus, "s", "queued")
  assert bus_queues.has_subscribers(bus)
  process.kill(owner)
  // The owner's watcher removes the rows after the monitor fires; that
  // removal is the behavior under test, so wait for it with a deadline.
  assert gone(bus, 500)
  bus_queues.publish_activity(bus, "s", "after exit")
  assert bus_queues.drain(subscription) == Ok(#([], False))
  assert bus_queues.filter_revision(subscription) == -1
}

fn gone(bus: Bus, tries: Int) -> Bool {
  poll.eventually(tries * 10, 10, fn() { !bus_queues.has_subscribers(bus) })
}

// ---- operation-sequence model -------------------------------------------------

type Op {
  Subscribe(slot: Int, members: List(Int))
  Unsubscribe(slot: Int)
  Invalidate(members: List(Int), size: Int)
  Activity(session: Int, size: Int)
  Mail(sender: Option(Int), recipient: Int, size: Int)
  /// `count` events at once: invalidations naming no session, or one
  /// session's activity.
  Burst(count: Int, size: Int, session: Option(Int))
  /// A refresh starts: it captures the filter revision.
  Capture(slot: Int)
  /// The refresh finishes with this membership.
  Refresh(slot: Int, members: List(Int))
  Drain(slot: Int)
  Rearm(slot: Int, consumed: Bool)
}

type Sub {
  Sub(
    id: Int,
    queue: List(String),
    count: Int,
    bytes: Int,
    invalidated: Bool,
    overflowed: Bool,
    woken: Bool,
    filter: Set(String),
    /// Filter changes so far, and the value when the last refresh started.
    changes: Int,
    captured: Option(Int),
  )
}

type Model {
  Model(subs: Dict(Int, Sub), next_id: Int, next_event: Int)
}

type Real {
  Real(subs: Dict(Int, #(Subscription, Option(Int))))
}

/// What a step did besides changing state: the wakes, by subscriber id, and
/// a drain's result.
type Seen {
  Seen(wakes: List(Int), drained: Option(Result(#(List(String), Bool), Nil)))
}

fn session(index: Int) -> String {
  "s" <> int.to_string(index)
}

fn members(indexes: List(Int)) -> List(String) {
  list.map(indexes, session)
}

fn slot() -> Generator(Int) {
  qcheck.bounded_int(0, 2)
}

fn session_index() -> Generator(Int) {
  qcheck.bounded_int(0, 3)
}

fn member_list() -> Generator(List(Int)) {
  qcheck.generic_list(session_index(), qcheck.bounded_int(0, 3))
}

fn size() -> Generator(Int) {
  qcheck.from_weighted_generators(#(8, qcheck.bounded_int(8, 64)), [
    #(1, qcheck.constant(4096)),
    #(1, qcheck.constant(300_000)),
    #(1, qcheck.constant(byte_limit / 2)),
    #(1, qcheck.constant(byte_limit)),
    #(1, qcheck.constant(byte_limit + 1)),
  ])
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(3, qcheck.map2(slot(), member_list(), Subscribe)),
    [
      #(1, qcheck.map(slot(), Unsubscribe)),
      #(3, qcheck.map2(member_list(), size(), Invalidate)),
      #(4, qcheck.map2(session_index(), size(), Activity)),
      #(
        2,
        qcheck.map3(
          qcheck.option_from(session_index()),
          session_index(),
          size(),
          Mail,
        ),
      ),
      #(
        2,
        qcheck.map3(
          qcheck.from_generators(qcheck.constant(64), [
            qcheck.constant(255),
            qcheck.constant(256),
            qcheck.constant(257),
          ]),
          qcheck.from_generators(qcheck.constant(16), [
            qcheck.constant(16_384),
          ]),
          qcheck.option_from(session_index()),
          Burst,
        ),
      ),
      #(2, qcheck.map(slot(), Capture)),
      #(2, qcheck.map2(slot(), member_list(), Refresh)),
      #(6, qcheck.map(slot(), Drain)),
      #(3, qcheck.map2(slot(), qcheck.bool(), Rearm)),
    ],
  )
}

/// Every case starts with three subscribers, so publications meet queues.
fn ops() -> Generator(List(Op)) {
  use #(first, second, third), rest <- qcheck.map2(
    qcheck.tuple3(member_list(), member_list(), member_list()),
    qcheck.generic_list(op(), qcheck.bounded_int(5, 60)),
  )
  [Subscribe(0, first), Subscribe(1, second), Subscribe(2, third), ..rest]
}

pub fn queues_follow_the_bounded_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let wakes = process.new_subject()
  use operations <- albedo_property.run(80, ops())
  // A bus per case, so a failed case leaves nothing for its shrinks.
  let bus = private_bus("model" <> int.to_string(unique()))
  let #(real, _) =
    list.fold(
      operations,
      #(Real(dict.new()), Model(dict.new(), 0, 0)),
      fn(state, operation) {
        let #(real, model) = state
        let #(model, expected) = model_step(model, operation)
        let #(real, drained) = real_step(bus, wakes, real, model, operation)
        let woke = collect(wakes, [])
        assert list.sort(woke, int.compare)
          == list.sort(expected.wakes, int.compare)
        assert drained == expected.drained
        assert bus_queues.has_subscribers(bus) == !dict.is_empty(model.subs)
        #(real, model)
      },
    )
  dict.each(real.subs, fn(_, entry) { bus_queues.unsubscribe(entry.0) })
  let _ = collect(wakes, [])
  Nil
}

fn collect(wakes: Subject(Int), seen: List(Int)) -> List(Int) {
  case process.receive(wakes, 0) {
    Ok(id) -> collect(wakes, [id, ..seen])
    Error(Nil) -> seen
  }
}

fn real_step(
  bus: Bus,
  wakes: Subject(Int),
  real: Real,
  model: Model,
  operation: Op,
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case operation {
    Subscribe(slot, indexes) ->
      subscribe_slot(bus, wakes, real, model, slot, indexes)
    Unsubscribe(slot) -> #(unsubscribe_slot(real, slot), None)
    Invalidate(indexes, size) -> {
      publish_invalidation(bus, step_events(model, 1, size), indexes)
      #(real, None)
    }
    Activity(index, size) -> {
      publish_activity(bus, step_events(model, 1, size), index)
      #(real, None)
    }
    Mail(sender, recipient, size) -> {
      publish_mail(bus, step_events(model, 1, size), sender, recipient)
      #(real, None)
    }
    Burst(count, size, None) -> {
      publish_invalidation(bus, step_events(model, count, size), [])
      #(real, None)
    }
    Burst(count, size, Some(index)) -> {
      publish_activity(bus, step_events(model, count, size), index)
      #(real, None)
    }
    Capture(slot) -> capture_revision(real, slot)
    Refresh(slot, indexes) -> refresh_filter(real, slot, indexes)
    Drain(slot) -> drain_slot(real, slot)
    Rearm(slot, consumed) -> rearm_slot(real, slot, consumed)
  }
}

fn drain_slot(
  real: Real,
  slot: Int,
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case dict.get(real.subs, slot) {
    Ok(#(subscription, _)) -> #(real, Some(bus_queues.drain(subscription)))
    Error(Nil) -> #(real, None)
  }
}

fn rearm_slot(
  real: Real,
  slot: Int,
  consumed: Bool,
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case dict.get(real.subs, slot) {
    Ok(#(subscription, _)) -> {
      bus_queues.rearm(subscription, consumed)
      #(real, None)
    }
    Error(Nil) -> #(real, None)
  }
}

/// Distinct bytes for event `n`, `size` bytes long unless its name is longer.
fn event(n: Int, size: Int) -> String {
  let name = "e" <> int.to_string(n) <> ":"
  name <> pad(size - string.code_unit_size(name))
}

fn pad(count: Int) -> String {
  case count > 0 {
    True -> copy("x", count)
    False -> ""
  }
}

@external(erlang, "binary", "copy")
fn copy(bytes: String, times: Int) -> String

fn model_step(model: Model, operation: Op) -> #(Model, Seen) {
  let none = Seen([], None)
  case operation {
    Subscribe(slot, indexes) -> model_subscribe(model, slot, indexes)
    Unsubscribe(slot) -> #(
      Model(..model, subs: dict.delete(model.subs, slot)),
      none,
    )
    Invalidate(indexes, size) -> model_invalidation(model, indexes, size)
    Activity(index, size) ->
      publish(
        model,
        [size],
        fn(sub) { set.contains(sub.filter, session(index)) },
        False,
      )
    Mail(sender, recipient, size) -> model_mail(model, sender, recipient, size)
    Burst(count, size, None) -> model_invalidation_burst(model, count, size)
    Burst(count, size, Some(index)) ->
      publish(
        model,
        list.repeat(size, count),
        fn(sub) { set.contains(sub.filter, session(index)) },
        False,
      )
    Capture(slot) ->
      update(model, slot, none, fn(sub) {
        #(Sub(..sub, captured: Some(sub.changes)), none)
      })
    Refresh(slot, indexes) -> model_refresh(model, slot, indexes)
    Drain(slot) -> model_drain(model, slot)
    Rearm(slot, consumed) -> model_rearm(model, slot, consumed)
  }
}

fn update(
  model: Model,
  slot: Int,
  missing: Seen,
  change: fn(Sub) -> #(Sub, Seen),
) -> #(Model, Seen) {
  case dict.get(model.subs, slot) {
    Error(Nil) -> #(model, missing)
    Ok(sub) -> {
      let #(sub, seen) = change(sub)
      #(Model(..model, subs: dict.insert(model.subs, slot, sub)), seen)
    }
  }
}

/// Publish one event per size, in order, to each subscriber `interested`
/// accepts.
fn publish(
  model: Model,
  sizes: List(Int),
  interested: fn(Sub) -> Bool,
  invalidates: Bool,
) -> #(Model, Seen) {
  list.fold(sizes, #(model, Seen([], None)), fn(state, size) {
    let #(model, seen) = state
    let text = event(model.next_event, size)
    let bytes = string.code_unit_size(text)
    let #(subs, woke) =
      dict.fold(model.subs, #(model.subs, seen.wakes), fn(acc, slot, sub) {
        let #(subs, woke) = acc
        case interested(sub) {
          False -> acc
          True -> {
            let #(sub, more) = admit(sub, text, bytes, invalidates)
            #(dict.insert(subs, slot, sub), list.append(more, woke))
          }
        }
      })
    #(Model(..model, subs:, next_event: model.next_event + 1), Seen(woke, None))
  })
}

fn admit(
  sub: Sub,
  text: String,
  bytes: Int,
  invalidates: Bool,
) -> #(Sub, List(Int)) {
  case sub.overflowed {
    True -> #(sub, [])
    False ->
      case sub.count + 1 > event_limit || sub.bytes + bytes > byte_limit {
        True ->
          wake(Sub(..sub, overflowed: True, queue: [], count: 0, bytes: 0))
        False ->
          wake(
            Sub(
              ..sub,
              queue: [text, ..sub.queue],
              count: sub.count + 1,
              bytes: sub.bytes + bytes,
              invalidated: sub.invalidated || invalidates,
            ),
          )
      }
  }
}

fn wake(sub: Sub) -> #(Sub, List(Int)) {
  case sub.woken {
    True -> #(sub, [])
    False -> #(Sub(..sub, woken: True), [sub.id])
  }
}

// ---- competing publishers -----------------------------------------------------

/// Publishers in separate processes race the reader's drains through the
/// compare-and-swap. Admission is bounded (docs/http-streams.md: "bounded
/// nonblocking admission"): a swap that loses `cas_attempts` times in a row
/// overflows the subscriber, so contention may overflow a queue under its
/// limits, and the client then refreshes. Either way nothing arrives twice
/// and each publisher's delivered events are its first ones, in order;
/// without overflow every event arrives. The exact limits without
/// contention are a_queue_overflows_one_past_either_limit_test's.
pub fn competing_publishers_lose_and_repeat_nothing_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let generator =
    qcheck.tuple2(
      qcheck.bounded_int(2, 6),
      qcheck.from_generators(qcheck.constant(60), [qcheck.constant(200)]),
    )
  use #(publishers, each) <- albedo_property.run(20, generator)
  let bus = private_bus("competing" <> int.to_string(unique()))
  let wakes = process.new_subject()
  let subscription =
    bus_queues.subscribe_filtered(
      bus,
      process.self(),
      fn() { process.send(wakes, Nil) },
      ["s"],
    )
  let done = process.new_subject()
  upto(1, publishers)
  |> list.each(fn(publisher) {
    process.spawn(fn() {
      upto(1, each)
      |> list.each(fn(n) {
        let text = int.to_string(publisher) <> ":" <> int.to_string(n)
        case n % 2 {
          0 -> bus_queues.publish_activity(bus, "s", text)
          _ -> bus_queues.publish_invalidate(bus, text, [])
        }
      })
      process.send(done, Nil)
    })
  })
  let #(received, overflowed) =
    read(subscription, wakes, done, publishers, [], False)
  bus_queues.unsubscribe(subscription)
  let total = publishers * each
  assert list.length(list.unique(received)) == list.length(received)
  case overflowed {
    True -> Nil
    False -> {
      assert list.length(received) == total
    }
  }
  upto(1, publishers)
  |> list.each(fn(publisher) {
    let prefix = int.to_string(publisher) <> ":"
    let own =
      list.filter(received, string.starts_with(_, prefix))
      |> list.map(fn(text) {
        let assert Ok(n) =
          int.parse(string.drop_start(text, string.length(prefix)))
        n
      })
    assert own == upto(1, list.length(own))
  })
}

/// Drain on each wake until every publisher finished and the queue is empty,
/// as a collection stream does.
fn read(
  subscription: Subscription,
  wakes: Subject(Nil),
  done: Subject(Nil),
  running: Int,
  received: List(String),
  overflowed: Bool,
) -> #(List(String), Bool) {
  let selector =
    process.new_selector()
    |> process.select_map(wakes, fn(_) { True })
    |> process.select_map(done, fn(_) { False })
  case process.selector_receive(selector, 5000) {
    Error(Nil) -> panic as "publishers never finished"
    Ok(woke) -> {
      let running = case woke {
        True -> running
        False -> running - 1
      }
      let #(received, overflowed) = case bus_queues.drain(subscription) {
        Ok(#(events, _)) -> #(list.append(received, events), overflowed)
        Error(Nil) -> #(received, True)
      }
      bus_queues.rearm(subscription, woke)
      case running {
        0 ->
          case bus_queues.drain(subscription) {
            Ok(#(events, _)) -> #(list.append(received, events), overflowed)
            Error(Nil) -> #(received, True)
          }
        _ -> read(subscription, wakes, done, running, received, overflowed)
      }
    }
  }
}

/// `from` through `to`, ascending.
fn upto(from: Int, to: Int) -> List(Int) {
  int.range(to, from - 1, [], list.prepend)
}

fn unique() -> Int {
  unique_integer([Positive])
}

type Positive {
  Positive
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(Positive)) -> Int

fn subscribe_slot(
  bus: Bus,
  wakes: Subject(Int),
  real: Real,
  model: Model,
  slot: Int,
  indexes: List(Int),
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case dict.get(real.subs, slot), dict.get(model.subs, slot) {
    Error(Nil), Ok(sub) -> {
      let subscription =
        bus_queues.subscribe_filtered(
          bus,
          process.self(),
          fn() { process.send(wakes, sub.id) },
          members(indexes),
        )
      #(Real(dict.insert(real.subs, slot, #(subscription, None))), None)
    }
    _, _ -> #(real, None)
  }
}

fn capture_revision(
  real: Real,
  slot: Int,
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case dict.get(real.subs, slot) {
    Ok(#(subscription, _)) -> #(
      Real(
        dict.insert(real.subs, slot, #(
          subscription,
          Some(bus_queues.filter_revision(subscription)),
        )),
      ),
      None,
    )
    Error(Nil) -> #(real, None)
  }
}

fn refresh_filter(
  real: Real,
  slot: Int,
  indexes: List(Int),
) -> #(Real, Option(Result(#(List(String), Bool), Nil))) {
  case dict.get(real.subs, slot) {
    Ok(#(subscription, Some(revision))) -> {
      bus_queues.set_filter(subscription, revision, members(indexes))
      #(Real(dict.insert(real.subs, slot, #(subscription, None))), None)
    }
    _ -> #(real, None)
  }
}

fn publish_invalidation(
  bus: Bus,
  events: List(String),
  indexes: List(Int),
) -> Nil {
  list.each(events, bus_queues.publish_invalidate(bus, _, members(indexes)))
}

fn publish_activity(bus: Bus, events: List(String), index: Int) -> Nil {
  list.each(events, bus_queues.publish_activity(bus, session(index), _))
}

fn publish_mail(
  bus: Bus,
  events: List(String),
  sender: Option(Int),
  recipient: Int,
) -> Nil {
  list.each(events, bus_queues.publish_mail(
    bus,
    option.map(sender, session),
    session(recipient),
    _,
  ))
}

fn model_subscribe(
  model: Model,
  slot: Int,
  indexes: List(Int),
) -> #(Model, Seen) {
  let none = Seen([], None)
  case dict.get(model.subs, slot) {
    Ok(_) -> #(model, none)
    Error(Nil) -> {
      let sub =
        Sub(
          id: model.next_id,
          queue: [],
          count: 0,
          bytes: 0,
          invalidated: False,
          overflowed: False,
          woken: False,
          filter: set.from_list(members(indexes)),
          changes: 0,
          captured: None,
        )
      #(
        Model(
          ..model,
          subs: dict.insert(model.subs, slot, sub),
          next_id: model.next_id + 1,
        ),
        none,
      )
    }
  }
}

fn model_invalidation(
  model: Model,
  indexes: List(Int),
  size: Int,
) -> #(Model, Seen) {
  let named = set.from_list(members(indexes))
  let widened =
    dict.map_values(model.subs, fn(_, sub) {
      Sub(..sub, filter: set.union(sub.filter, named), changes: sub.changes + 1)
    })
  publish(Model(..model, subs: widened), [size], fn(_) { True }, True)
}

fn model_mail(
  model: Model,
  sender: Option(Int),
  recipient: Int,
  size: Int,
) -> #(Model, Seen) {
  publish(
    model,
    [size],
    fn(sub) {
      set.contains(sub.filter, session(recipient))
      || case sender {
        Some(index) -> set.contains(sub.filter, session(index))
        None -> False
      }
    },
    False,
  )
}

fn model_invalidation_burst(
  model: Model,
  count: Int,
  size: Int,
) -> #(Model, Seen) {
  let widened =
    dict.map_values(model.subs, fn(_, sub) {
      Sub(..sub, changes: sub.changes + count)
    })
  publish(
    Model(..model, subs: widened),
    list.repeat(size, count),
    fn(_) { True },
    True,
  )
}

fn model_refresh(
  model: Model,
  slot: Int,
  indexes: List(Int),
) -> #(Model, Seen) {
  let none = Seen([], None)
  update(model, slot, none, fn(sub) {
    case sub.captured {
      Some(changes) if changes == sub.changes -> #(
        Sub(
          ..sub,
          filter: set.from_list(members(indexes)),
          changes: sub.changes + 1,
          captured: None,
        ),
        none,
      )
      _ -> #(Sub(..sub, captured: None), none)
    }
  })
}

fn model_drain(model: Model, slot: Int) -> #(Model, Seen) {
  let none = Seen([], None)
  update(model, slot, none, fn(sub) {
    case sub.overflowed {
      True -> #(sub, Seen([], Some(Error(Nil))))
      False -> #(
        Sub(..sub, queue: [], count: 0, bytes: 0, invalidated: False),
        Seen([], Some(Ok(#(list.reverse(sub.queue), sub.invalidated)))),
      )
    }
  })
}

fn model_rearm(model: Model, slot: Int, consumed: Bool) -> #(Model, Seen) {
  let none = Seen([], None)
  update(model, slot, none, fn(sub) {
    let sub = case consumed {
      True -> Sub(..sub, woken: False)
      False -> sub
    }
    case sub.overflowed || sub.count > 0 {
      True -> {
        let #(sub, woke) = wake(sub)
        #(sub, Seen(woke, None))
      }
      False -> #(sub, none)
    }
  })
}

/// Event names use the model counter after admission, so both sides see the same bytes.
fn step_events(model: Model, count: Int, size: Int) -> List(String) {
  upto(model.next_event - count, model.next_event - 1)
  |> list.map(event(_, size))
}

fn unsubscribe_slot(real: Real, slot: Int) -> Real {
  case dict.get(real.subs, slot) {
    Ok(#(subscription, _)) -> {
      bus_queues.unsubscribe(subscription)
      Real(dict.delete(real.subs, slot))
    }
    Error(Nil) -> real
  }
}
