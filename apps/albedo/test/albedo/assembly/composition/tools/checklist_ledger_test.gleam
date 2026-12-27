//// The checklist ledger against a model over generated histories of adds,
//// checks and session deletes in two sessions (ledger.gleam: at most 50
//// open items, the 50 most recently checked kept, 500-scalar texts). The
//// defects: an add past the open limit stored or the state changed by the
//// refusal, a checked item dropped by creation order instead of completion
//// order, a re-check that moves an item's completion, an item of another
//// session or a deleted one checked, a listing out of order, and a delete
//// that reaches the other session. Histories run long enough that both
//// limits bind. The ledger is a store owner, so an in-memory store is the
//// cheapest place to see it.
////
//// The extension's stop hook reads the same ledger: it keeps a turn going
//// once, listing the session's open items, when the model stops with an
//// open item it was not yet reminded of since the person last wrote, no
//// background wake is pending, and no hook has held the turn yet. Its
//// defects are a reminder that loops (holding a turn already held), one that
//// never comes, one that repeats on every wake, one that interrupts a wait,
//// and one that lists checked items or another session's.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_checklist/extension as checklist
import albedo_ext_checklist/generated/sql/ledger_sql
import albedo_ext_checklist/ledger
import albedo_property
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Text {
  Plain(n: Int)
  /// Only whitespace.
  Blank
  /// One scalar past the limit.
  Long
  /// Exactly at the limit once trimmed.
  AtLimit
}

type Op {
  Add(session: Int, text: Text)
  /// `count` plain adds in a row, so the open limit binds.
  Burst(session: Int, count: Int)
  /// Checks the item created `back` items before the newest, of either
  /// session, or an id nothing has when there is none.
  Check(session: Int, back: Int)
  /// Checks the session's `count` oldest open items, so the checked limit
  /// binds.
  Sweep(session: Int, count: Int)
  Forget(session: Int)
}

type Book {
  /// Open items oldest first; checked items in completion order, oldest
  /// first.
  Book(open: List(#(Int, String)), done: List(#(Int, String)))
}

type Model {
  Model(books: Dict(Int, Book), created: List(Int))
}

fn session_name(session: Int) -> String {
  "session-" <> int.to_string(session)
}

fn session() -> Generator(Int) {
  qcheck.from_weighted_generators(#(4, qcheck.return(0)), [
    #(1, qcheck.return(1)),
  ])
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      10,
      qcheck.map2(session(), qcheck.bounded_int(0, 1000), fn(session, n) {
        Add(session, Plain(n))
      }),
    ),
    [
      #(1, qcheck.map(session(), fn(session) { Add(session, Blank) })),
      #(1, qcheck.map(session(), fn(session) { Add(session, Long) })),
      #(1, qcheck.map(session(), fn(session) { Add(session, AtLimit) })),
      #(
        3,
        qcheck.map2(session(), qcheck.bounded_int(1, 60), fn(session, count) {
          Burst(session, count)
        }),
      ),
      #(
        8,
        qcheck.map2(session(), qcheck.bounded_int(0, 40), fn(session, back) {
          Check(session, back)
        }),
      ),
      #(
        3,
        qcheck.map2(session(), qcheck.bounded_int(1, 40), fn(session, count) {
          Sweep(session, count)
        }),
      ),
      #(1, qcheck.map(session(), Forget)),
    ],
  )
}

fn raw(text: Text) -> String {
  case text {
    Plain(n) ->
      case n % 3 {
        0 -> "item " <> int.to_string(n)
        1 -> "  item " <> int.to_string(n) <> "\n"
        _ -> "é " <> int.to_string(n)
      }
    Blank -> " \t\n "
    Long -> string.repeat("é", ledger.max_text + 1)
    AtLimit -> "  " <> string.repeat("é", ledger.max_text) <> "  "
  }
}

pub fn the_ledger_matches_a_model_over_long_histories_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  use ops <- albedo_property.run(
    40,
    qcheck.generic_list(op(), qcheck.bounded_int(0, 120)),
  )
  let assert Ok(opened) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(opened, "checklist", ledger.tables)
  let assert Ok(Nil) = storage.query(scope, ledger_sql.initialise_schema)
  let empty = Book([], [])
  let model = Model(dict.from_list([#(0, empty), #(1, empty)]), [])
  list.fold(ops, model, fn(model, op) {
    let model = step(scope, model, op)
    compare(scope, model, 0)
    compare(scope, model, 1)
    model
  })
  assert store.close(opened) == Ok(Nil)
}

fn book(model: Model, session: Int) -> Book {
  let assert Ok(book) = dict.get(model.books, session)
  book
}

fn step(scope: storage.Storage, model: Model, op: Op) -> Model {
  case op {
    Add(session, text) -> add_step(scope, model, session, text)
    Burst(session, count) ->
      int.range(from: 0, to: count, with: model, run: fn(model, n) {
        step(scope, model, Add(session, Plain(n)))
      })
    Sweep(session, count) ->
      book(model, session).open
      |> list.take(count)
      |> list.fold(model, fn(model, pair) {
        check(scope, model, session, pair.0)
      })
    Check(session, back) -> {
      let id = case list.drop(list.reverse(model.created), back) {
        [id, ..] -> id
        [] -> 1_000_000 + back
      }
      check(scope, model, session, id)
    }
    Forget(session) -> {
      let assert Ok(Nil) =
        storage.query(scope, fn(db) {
          ledger_sql.delete_session(db: db, session: session_name(session))
        })
      Model(..model, books: dict.insert(model.books, session, Book([], [])))
    }
  }
}

fn add_step(
  scope: storage.Storage,
  model: Model,
  session: Int,
  text: Text,
) -> Model {
  let answer = ledger.add(scope, session_name(session), raw(text))
  let trimmed = string.trim(raw(text))
  let current = book(model, session)
  case text {
    Blank | Long -> {
      let assert Error(ledger.Invalid(_)) = answer
      model
    }
    _ ->
      case list.length(current.open) >= ledger.max_open {
        True -> {
          assert answer == Error(ledger.Full)
          model
        }
        False -> {
          let assert Ok(item) = answer
          assert item.text == trimmed
          assert !item.done
          assert item.session == session_name(session)
          // Ids are never reused, even after a delete.
          assert !list.contains(model.created, item.id)
          let current =
            Book(
              ..current,
              open: list.append(current.open, [#(item.id, trimmed)]),
            )
          Model(
            dict.insert(model.books, session, current),
            list.append(model.created, [item.id]),
          )
        }
      }
  }
}

fn check(scope: storage.Storage, model: Model, session: Int, id: Int) -> Model {
  let answer = ledger.check(scope, session_name(session), id)
  let current = book(model, session)
  case list.key_find(current.open, id), list.key_find(current.done, id) {
    Ok(text), _ -> {
      let assert Ok(item) = answer
      assert item.id == id && item.done && item.text == text
      let done = list.append(current.done, [#(id, text)])
      let excess = list.length(done) - ledger.max_done
      let done = list.drop(done, int.max(excess, 0))
      let current =
        Book(list.filter(current.open, fn(pair) { pair.0 != id }), done)
      Model(..model, books: dict.insert(model.books, session, current))
    }
    Error(Nil), Ok(text) -> {
      // A second check changes nothing, not even the completion order.
      let assert Ok(item) = answer
      assert item.id == id && item.done && item.text == text
      model
    }
    Error(Nil), Error(Nil) -> {
      assert answer == Error(ledger.NotFound)
      model
    }
  }
}

fn compare(scope: storage.Storage, model: Model, session: Int) -> Nil {
  let book = book(model, session)
  let name = session_name(session)
  let assert Ok(open) = ledger.open(scope, name)
  assert list.map(open, fn(item) { #(item.id, item.text) }) == book.open
  // Open items first, then checked ones, newest first within each.
  let assert Ok(items) = ledger.items(scope, name)
  let by_id_desc = fn(pairs: List(#(Int, String))) {
    list.sort(pairs, fn(a, b) { int.compare(b.0, a.0) })
  }
  assert list.map(items, fn(item) { #(item.id, item.text, item.done) })
    == list.append(
      by_id_desc(book.open) |> list.map(fn(pair) { #(pair.0, pair.1, False) }),
      by_id_desc(book.done) |> list.map(fn(pair) { #(pair.0, pair.1, True) }),
    )
}

/// Checking the oldest item last keeps it over items created after it but
/// checked earlier: retention follows completion, not creation.
pub fn retention_follows_completion_order_test() -> Nil {
  let assert Ok(opened) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(opened, "checklist", ledger.tables)
  let assert Ok(Nil) = storage.query(scope, ledger_sql.initialise_schema)
  let assert Ok(old) = ledger.add(scope, "s", "first created, last checked")
  let ids =
    int.range(from: 0, to: ledger.max_done, with: [], run: fn(ids, n) {
      let assert Ok(item) = ledger.add(scope, "s", "done " <> int.to_string(n))
      let assert Ok(_) = ledger.check(scope, "s", item.id)
      [item.id, ..ids]
    })
    |> list.reverse
  let assert [first_done, ..] = ids
  // Checking an item again does not refresh it.
  let assert Ok(_) = ledger.check(scope, "s", first_done)
  let assert Ok(_) = ledger.check(scope, "s", old.id)
  let assert Ok(items) = ledger.items(scope, "s")
  let kept = list.map(items, fn(item) { item.id })
  assert list.contains(kept, old.id)
  assert !list.contains(kept, first_done)
  assert list.length(kept) == ledger.max_done
  assert store.close(opened) == Ok(Nil)
}

/// The stop hook blocks the first stop of a turn with open items and no
/// pending wake, and its reminder names this session's open items only.
pub fn the_stop_hook_holds_a_turn_once_while_items_are_open_test() -> Nil {
  let assert Ok(opened) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(opened, "checklist", ledger.tables)
  let assert Ok(Nil) = storage.query(scope, ledger_sql.initialise_schema)
  let assert Ok(remind) =
    list.find_map(checklist.extension().plugins, fn(plugin) {
      case plugin {
        extension.HookPlugin(hook:, ..) -> Ok(hook)
        _ -> Error(Nil)
      }
    })
  use #(#(open, checked), held, quieted, awaiting) <- albedo_property.run(
    40,
    qcheck.map4(
      qcheck.map2(qcheck.bounded_int(0, 3), qcheck.bounded_int(0, 2), fn(a, b) {
        #(a, b)
      }),
      qcheck.bounded_int(0, 2),
      qcheck.bool(),
      qcheck.bool(),
      fn(counts, held, quieted, awaiting) { #(counts, held, quieted, awaiting) },
    ),
  )
  let session = "hook-" <> int.to_string(int.random(1_000_000_000))
  // Another session's open item must not reach this session's reminder.
  let assert Ok(foreign) = ledger.add(scope, session <> "-other", "foreign")
  let open_ids =
    int.range(from: 0, to: open, with: [], run: fn(ids, n) {
      let assert Ok(item) =
        ledger.add(scope, session, "open " <> int.to_string(n))
      [item.id, ..ids]
    })
  let checked_ids =
    int.range(from: 0, to: checked, with: [], run: fn(ids, n) {
      let assert Ok(item) =
        ledger.add(scope, session, "checked " <> int.to_string(n))
      let assert Ok(_) = ledger.check(scope, session, item.id)
      [item.id, ..ids]
    })
  let context = hook.Context(session, "/tmp", scope)
  let verdict =
    remind(context, hook.Stopping("done", held:, quieted:, awaiting:))
  case open > 0 && held == 0 && !awaiting {
    False -> {
      assert verdict == hook.proceed
    }
    True -> {
      let assert Some(reminder) = verdict.block
      assert list.all(open_ids, fn(id) { names(reminder, id) })
      assert !list.any(checked_ids, fn(id) { names(reminder, id) })
      assert !names(reminder, foreign.id)
      assert verdict.halt == None
    }
  }
  // Only a stop is held.
  assert remind(context, hook.Prompted("hello", None)) == hook.proceed
}

/// A reminder comes once for what the person asked: wakes from jobs or
/// letters do not repeat it, a new item or the person writing again brings
/// it back, and a stop with a wake pending waits.
pub fn the_stop_hook_reminds_once_until_the_person_writes_or_an_item_is_added_test() -> Nil {
  let assert Ok(opened) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(opened, "checklist", ledger.tables)
  let assert Ok(Nil) = storage.query(scope, ledger_sql.initialise_schema)
  let assert Ok(remind) =
    list.find_map(checklist.extension().plugins, fn(plugin) {
      case plugin {
        extension.HookPlugin(hook:, ..) -> Ok(hook)
        _ -> Error(Nil)
      }
    })
  let context = hook.Context("s", "/tmp", scope)
  let stop = fn(awaiting) {
    remind(context, hook.Stopping("", held: 0, quieted: False, awaiting:))
  }
  let assert Ok(first) = ledger.add(scope, "s", "first")
  // A job will wake the session: the work is not over yet.
  assert stop(True) == hook.proceed
  let assert Some(reminder) = stop(False).block
  assert names(reminder, first.id)
  // A wake from a job or a letter ends with the same item open.
  assert stop(False) == hook.proceed
  assert remind(context, hook.Prompted("job finished", None)) == hook.proceed
  assert stop(False) == hook.proceed
  // A new item brings the reminder back, listing every open item.
  let assert Ok(second) = ledger.add(scope, "s", "second")
  let assert Some(reminder) = stop(False).block
  assert names(reminder, first.id) && names(reminder, second.id)
  assert stop(False) == hook.proceed
  // The person writes again, so the end of that work reminds once more.
  assert remind(context, hook.Prompted("carry on", Some("carry on")))
    == hook.proceed
  let assert Some(_) = stop(False).block
  // Nothing open, nothing to remind of.
  let assert Ok(_) = ledger.check(scope, "s", first.id)
  let assert Ok(_) = ledger.check(scope, "s", second.id)
  assert remind(context, hook.Prompted("thanks", Some("thanks")))
    == hook.proceed
  assert stop(False) == hook.proceed
  assert store.close(opened) == Ok(Nil)
}

/// Whether `reminder` lists item `id`, as `#<id>` at the start of a line.
fn names(reminder: String, id: Int) -> Bool {
  string.contains(reminder, "\n- #" <> int.to_string(id) <> " ")
}
