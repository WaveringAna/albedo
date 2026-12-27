import albedo_property
import albedo_protect
import albedo_sdk/core_tables
import albedo_sdk/store
import albedo_sdk/table_fixture
import albedo_sqlite
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import qcheck
import sqlight

/// One `writing` run of the after-commit property. Only a rollback drops a
/// notification: a run that fails outside a transaction keeps what it wrote
/// and its notification, as does a transaction it committed before failing.
type Step {
  WriteOk(tag: String, register_callback: Bool)
  /// Writes, asks for a notification, then fails without a transaction.
  WriteErrAfterCallback(tag: String)
  /// Writes and asks inside a transaction that it then rolls back.
  TxErrAfterCallback(tag: String)
  /// Commits a transaction that wrote and asked, then fails.
  TxCommittedThenErr(tag: String)
  ReentrantOk(outer_tag: String, inner_tag: String)
  ReentrantErr(outer_tag: String, inner_tag: String)
}

type Model {
  Model(rows: List(String), events: List(String))
}

fn stub_tables() -> core_tables.Tables {
  let base = table_fixture.tables()
  core_tables.Tables(
    ..base,
    images: core_tables.Images(..base.images, payload: fn(db, hash) {
      albedo_sqlite.rows(
        "SELECT data FROM images WHERE hash = ?1",
        on: db,
        with: [sqlight.text(hash)],
        expecting: decode.at([0], decode.bit_array)
          |> decode.map(core_tables.Bytes),
      )
      |> result.map(list.first)
      |> result.map(option.from_result)
    }),
  )
}

fn start_memory_store() -> store.Store {
  let assert Ok(started) =
    store.start(
      ":memory:",
      fn(db: sqlight.Connection) -> Result(Nil, String) {
        albedo_sqlite.run(
          "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, val TEXT NOT NULL)",
          on: db,
          with: [],
        )
      },
      stub_tables(),
    )
  started
}

fn drain_events(
  inbox: process.Subject(String),
  acc: List(String),
) -> List(String) {
  case process.receive(inbox, 0) {
    Ok(event) -> drain_events(inbox, [event, ..acc])
    Error(Nil) -> list.reverse(acc)
  }
}

pub fn store_after_commit_sequence_property_test() -> Nil {
  let step_choices = after_commit_steps()

  let sequence_gen = albedo_property.sequence(step_choices, 1, 12)

  albedo_property.run(30, sequence_gen, fn(steps: List(Step)) -> Nil {
    let db_store = start_memory_store()
    albedo_protect.finally(
      fn() -> Nil {
        let events = process.new_subject()
        let final_model =
          list.fold(
            steps,
            Model(rows: [], events: []),
            fn(model: Model, step: Step) -> Model {
              run_step(db_store, events, model, step)
            },
          )

        // The writer sends a run's post-commit notifications after its reply,
        // so answer one more query first: the writer handles messages in
        // order, so every earlier notification is in the mailbox by then.
        let actual_rows =
          store.query(db_store, fn(db: sqlight.Connection) -> List(String) {
            let assert Ok(rows) =
              albedo_sqlite.rows(
                "SELECT val FROM items ORDER BY id ASC",
                on: db,
                with: [],
                expecting: decode.at([0], decode.string),
              )
            rows
          })
        assert actual_rows == list.reverse(final_model.rows)

        let actual_events = drain_events(events, [])
        assert actual_events == list.reverse(final_model.events)
      },
      fn() -> Nil {
        assert store.close(db_store) == Ok(Nil)
      },
    )
  })
}

fn after_commit_steps() -> List(#(Int, qcheck.Generator(Step))) {
  let id_gen = qcheck.bounded_int(1, 1000)
  [
    #(
      3,
      qcheck.map2(id_gen, qcheck.bool(), fn(n: Int, cb: Bool) -> Step {
        WriteOk("ok-" <> int.to_string(n), cb)
      }),
    ),
    #(
      3,
      qcheck.map(id_gen, fn(n: Int) -> Step {
        WriteErrAfterCallback("err-" <> int.to_string(n))
      }),
    ),
    #(
      2,
      qcheck.map(id_gen, fn(n: Int) -> Step {
        TxErrAfterCallback("txerr-" <> int.to_string(n))
      }),
    ),
    #(
      2,
      qcheck.map(id_gen, fn(n: Int) -> Step {
        TxCommittedThenErr("txok-" <> int.to_string(n))
      }),
    ),
    #(
      2,
      qcheck.map2(id_gen, id_gen, fn(a: Int, b: Int) -> Step {
        ReentrantOk(
          "outer-ok-" <> int.to_string(a),
          "inner-ok-" <> int.to_string(b),
        )
      }),
    ),
    #(
      3,
      qcheck.map2(id_gen, id_gen, fn(a: Int, b: Int) -> Step {
        ReentrantErr(
          "outer-keep-" <> int.to_string(a),
          "inner-keep-" <> int.to_string(b),
        )
      }),
    ),
  ]
}

fn run_step(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  step: Step,
) -> Model {
  case step {
    WriteOk(tag, register_callback) ->
      write_ok(db_store, events, model, tag, register_callback)

    WriteErrAfterCallback(tag) ->
      write_err_after_callback(db_store, events, model, tag)

    TxCommittedThenErr(tag) ->
      tx_committed_then_err(db_store, events, model, tag)

    TxErrAfterCallback(tag) ->
      tx_err_after_callback(db_store, events, model, tag)

    ReentrantOk(outer_tag, inner_tag) ->
      reentrant_ok(db_store, events, model, outer_tag, inner_tag)

    ReentrantErr(outer_tag, inner_tag) ->
      reentrant_err(db_store, events, model, outer_tag, inner_tag)
  }
}

fn write_ok(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  tag: String,
  register_callback: Bool,
) -> Model {
  let assert Ok(Nil) =
    store.writing(db_store, fn(db: sqlight.Connection) -> Result(Nil, String) {
      let assert Ok(Nil) =
        albedo_sqlite.run("INSERT INTO items (val) VALUES (?1)", on: db, with: [
          sqlight.text(tag),
        ])
      case register_callback {
        True ->
          store.after_commit(db, fn() -> Nil { process.send(events, tag) })
        False -> Nil
      }
      Ok(Nil)
    })
  let next_events = case register_callback {
    True -> [tag, ..model.events]
    False -> model.events
  }
  Model(rows: [tag, ..model.rows], events: next_events)
}

fn write_err_after_callback(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  tag: String,
) -> Model {
  let assert Error("write-failed") =
    store.writing(db_store, fn(db: sqlight.Connection) -> Result(Nil, String) {
      let assert Ok(Nil) =
        albedo_sqlite.run("INSERT INTO items (val) VALUES (?1)", on: db, with: [
          sqlight.text(tag),
        ])
      store.after_commit(db, fn() -> Nil { process.send(events, tag) })
      Error("write-failed")
    })
  Model(rows: [tag, ..model.rows], events: [tag, ..model.events])
}

fn tx_committed_then_err(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  tag: String,
) -> Model {
  let assert Error("after-commit-failed") =
    store.writing(db_store, fn(db: sqlight.Connection) -> Result(Nil, String) {
      let assert Ok(Nil) =
        store.transaction(db, fn() -> Result(Nil, String) {
          let assert Ok(Nil) =
            albedo_sqlite.run(
              "INSERT INTO items (val) VALUES (?1)",
              on: db,
              with: [sqlight.text(tag)],
            )
          store.after_commit(db, fn() -> Nil { process.send(events, tag) })
          Ok(Nil)
        })
      Error("after-commit-failed")
    })
  Model(rows: [tag, ..model.rows], events: [tag, ..model.events])
}

fn tx_err_after_callback(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  tag: String,
) -> Model {
  let assert Error("tx-failed") =
    store.writing(db_store, fn(db: sqlight.Connection) -> Result(Nil, String) {
      store.transaction(db, fn() -> Result(Nil, String) {
        let assert Ok(Nil) =
          albedo_sqlite.run(
            "INSERT INTO items (val) VALUES (?1)",
            on: db,
            with: [sqlight.text(tag)],
          )
        store.after_commit(db, fn() -> Nil { process.send(events, tag) })
        Error("tx-failed")
      })
    })
  model
}

fn reentrant_ok(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  outer_tag: String,
  inner_tag: String,
) -> Model {
  let _: Nil =
    store.query(db_store, fn(outer_db: sqlight.Connection) -> Nil {
      store.after_commit(outer_db, fn() -> Nil {
        process.send(events, outer_tag)
      })
      let assert Ok(Nil) =
        store.writing(db_store, fn(inner_db: sqlight.Connection) -> Result(
          Nil,
          String,
        ) {
          let assert Ok(Nil) =
            albedo_sqlite.run(
              "INSERT INTO items (val) VALUES (?1)",
              on: inner_db,
              with: [sqlight.text(inner_tag)],
            )
          store.after_commit(inner_db, fn() -> Nil {
            process.send(events, inner_tag)
          })
          Ok(Nil)
        })
      Nil
    })
  Model(rows: [inner_tag, ..model.rows], events: [
    inner_tag,
    outer_tag,
    ..model.events
  ])
}

fn reentrant_err(
  db_store: store.Store,
  events: process.Subject(String),
  model: Model,
  outer_tag: String,
  inner_tag: String,
) -> Model {
  let _: Nil =
    store.query(db_store, fn(outer_db: sqlight.Connection) -> Nil {
      store.after_commit(outer_db, fn() -> Nil {
        process.send(events, outer_tag)
      })
      let assert Error("reentrant-failed") =
        store.writing(db_store, fn(inner_db: sqlight.Connection) -> Result(
          Nil,
          String,
        ) {
          store.after_commit(inner_db, fn() -> Nil {
            process.send(events, inner_tag)
          })
          Error("reentrant-failed")
        })
      Nil
    })
  Model(rows: model.rows, events: [inner_tag, outer_tag, ..model.events])
}

pub fn store_close_idempotent_and_concurrent_test() -> Nil {
  let s1 = start_memory_store()
  assert store.close(s1) == Ok(Nil)
  assert store.close(s1) == Ok(Nil)
  let assert Error("the store stopped") =
    store.writing(s1, fn(_db: sqlight.Connection) -> Result(Nil, String) {
      Ok(Nil)
    })

  let s2 = start_memory_store()
  let done = process.new_subject()
  list.each([1, 2, 3, 4], fn(worker_id: Int) -> Nil {
    let _ =
      process.spawn(fn() -> Nil {
        assert store.close(s2) == Ok(Nil)
        process.send(done, worker_id)
      })
    Nil
  })
  list.each([1, 2, 3, 4], fn(_: Int) -> Nil {
    let assert Ok(_) = process.receive(done, 5000)
    Nil
  })
  assert store.close(s2) == Ok(Nil)
}

/// A close queued behind a run that has not finished cannot be confirmed in
/// time: it says so rather than returning as if the store were closed, and
/// that same close still happens once the run ends, with no second close.
pub fn store_close_reports_a_close_still_queued_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let s = start_memory_store()
  let started = process.new_subject()
  let _ =
    process.spawn(fn() -> Nil {
      store.queue_alone(s, fn(_db: sqlight.Connection) -> Nil {
        let gate = process.new_subject()
        process.send(started, gate)
        process.receive_forever(gate)
      })
    })
  let assert Ok(gate) = process.receive(started, 10_000)
  let writer = process.monitor(store.owner(s))
  assert store.close_within(s, 100) == Error(store.CloseTimedOut)
  process.send(gate, Nil)
  let assert Ok(process.Normal) =
    process.new_selector()
    |> process.select_specific_monitor(writer, fn(down) { down.reason })
    |> process.selector_receive(10_000)
  // That close finished cleanly, so closing the stopped store is fine.
  assert store.close(s) == Ok(Nil)
}

/// How the writer of a store came to stop before a close asked it to.
type WriterEnd {
  /// An earlier close finished.
  ClosedBefore
  /// It was killed before any close.
  KilledBefore
  /// It died while closing, before it confirmed: here a stop callback kills
  /// it, as a read pool that will not close crashes it.
  DiedWhileClosing
}

/// Only a close the writer finished is a closed store. A writer that died
/// without closing its connections, before or during the close, makes the
/// close fail, however many times it is asked.
pub fn store_close_fails_when_the_writer_died_without_closing_property_test() -> Nil {
  let end_gen =
    qcheck.from_generators(qcheck.return(ClosedBefore), [
      qcheck.return(KilledBefore),
      qcheck.return(DiedWhileClosing),
    ])
  use end <- albedo_property.run(9, end_gen)
  let s = start_memory_store()
  // The writer is linked to its starter; its death here is the case itself.
  process.unlink(store.owner(s))
  let writer = process.monitor(store.owner(s))
  let first = case end {
    ClosedBefore -> store.close(s)
    KilledBefore -> {
      process.kill(store.owner(s))
      let assert Ok(_) =
        process.new_selector()
        |> process.select_specific_monitor(writer, fn(_) { Nil })
        |> process.selector_receive(10_000)
      store.close(s)
    }
    DiedWhileClosing -> {
      let assert Ok(Nil) =
        store.stop_before_close(s, fn() { process.kill(process.self()) })
      store.close(s)
    }
  }
  let expected = case end {
    ClosedBefore -> Ok(Nil)
    KilledBefore | DiedWhileClosing -> Error(store.CloseFailed)
  }
  assert first == expected
  assert store.close(s) == expected
}
