//// Identified compactions' receipts against a model of their states, over
//// generated admissions (same and changed intents, expired identities, a
//// second compaction of a busy session), terminal writes that the store
//// refuses, and interruptions. Catches a reused identity that starts a
//// second compaction or accepts another intent, a refused terminal write
//// that frees the session's admission or loses the running receipt, a retry
//// that writes twice, an interruption that reaches another session or a
//// finished receipt, and an expired identity admitted. The failure point is
//// a SQLite trigger on the terminal write, as an unavailable store would
//// refuse it; the session actor's retry of that write is the session area's.

import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/operations
import albedo/runtime/services/core_store
import albedo/session/turns/compaction_action
import albedo/support/store_fixture
import albedo_clock
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite
import albedo_wire/sessions as wire
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import qcheck
import sqlight

type Op {
  /// Compact `target` under identity `id` with `strategy`; an expired
  /// identity was minted eight days ago.
  Admit(id: Int, target: Int, strategy: String, expired: Bool)
  /// The compaction behind `id` ends; the store refuses the write when
  /// `refused`.
  Finish(id: Int, refused: Bool)
  /// The owner of session `target` died.
  Interrupt(target: Int)
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn op_generator() -> qcheck.Generator(Op) {
  let id = qcheck.bounded_int(0, 3)
  let target = qcheck.bounded_int(0, 1)
  qcheck.from_weighted_generators(
    #(4, {
      use id <- qcheck.bind(id)
      use target <- qcheck.bind(target)
      use strategy <- qcheck.bind(pick(["rolling", "coding-lcm"]))
      use expired <- qcheck.map(
        qcheck.from_weighted_generators(#(5, qcheck.return(False)), [
          #(1, qcheck.return(True)),
        ]),
      )
      Admit(id, target, strategy, expired)
    }),
    [
      #(3, {
        use id <- qcheck.bind(id)
        use refused <- qcheck.map(qcheck.bool())
        Finish(id, refused)
      }),
      #(1, qcheck.map(target, Interrupt)),
    ],
  )
}

/// A receipt: its session, intent, and the state its response says, with
/// whether it still holds its session's admission.
type Receipt {
  Receipt(target: String, strategy: String, state: String, active: Bool)
}

type Model {
  Model(receipts: Dict(String, Receipt))
}

/// A lowercase UUIDv7 minted at `ms`, distinct per `index`.
fn identity(ms: Int, index: Int) -> String {
  let hex = string.pad_start(int.to_base16(ms), 12, "0") |> string.lowercase
  let tail = string.pad_start(int.to_string(index), 12, "0")
  string.slice(hex, 0, 8)
  <> "-"
  <> string.slice(hex, 8, 4)
  <> "-7000-8000-"
  <> tail
}

fn session(target: Int) -> String {
  "receipts-" <> int.to_string(target)
}

fn ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  list.each([0, 1], fn(target) {
    let assert Ok(_) =
      conversation.create(
        ledger,
        session_info.Info(
          session(target),
          "new session",
          "/tmp",
          "provider",
          "model",
          types.Responses,
          session_info.Idle,
          None,
          None,
          None,
          False,
          None,
          None,
          None,
        ),
      )
  })
  ledger
}

/// What the store holds for `id`, as the model spells it.
fn stored(ledger: store.Store, id: String) -> Option(Receipt) {
  let assert Ok(rows) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT target,fingerprint,json_extract(response,'$.state'),terminal_at IS NULL FROM operations WHERE id=?",
        on: db,
        with: [sqlight.text(id)],
        expecting: {
          use target <- decode.field(0, decode.string)
          use fingerprint <- decode.field(1, decode.string)
          use state <- decode.field(2, decode.string)
          use active <- decode.field(3, sqlight.decode_bool())
          decode.success(#(target, fingerprint, state, active))
        },
      )
    })
  case rows {
    [] -> None
    [#(target, fingerprint, state, active), ..] -> {
      let strategy = case
        fingerprint
        == { compaction_action.request(id, target, Some("rolling")) }.fingerprint
      {
        True -> "rolling"
        False -> "coding-lcm"
      }
      Some(Receipt(target, strategy, state, active))
    }
  }
}

fn admit(
  ledger: store.Store,
  id: String,
  target: String,
  strategy: String,
) -> Result(Bool, refusal.Refusal) {
  let request = compaction_action.request(id, target, Some(strategy))
  store.query(ledger, fn(db) {
    operations.admit_compaction_in(
      db,
      request,
      compaction_action.receipt(
        id,
        target,
        wire.CompactionReceiptStateRunning,
        None,
      ),
      fn(_) { Ok(Nil) },
    )
  })
  |> result_map(fn(admitted) { admitted.1 })
}

fn result_map(result: Result(a, e), f: fn(a) -> b) -> Result(b, e) {
  case result {
    Ok(value) -> Ok(f(value))
    Error(error) -> Error(error)
  }
}

fn finish(
  ledger: store.Store,
  id: String,
  target: String,
  refused: Bool,
) -> Result(Nil, String) {
  let assert Ok(_) = case refused {
    True ->
      store.query(ledger, fn(db) {
        albedo_sqlite.exec(
          "CREATE TRIGGER refuse_terminal BEFORE UPDATE OF terminal_at ON operations WHEN NEW.terminal_at IS NOT NULL BEGIN SELECT RAISE(FAIL,'terminal receipt unavailable'); END",
          on: db,
        )
      })
    False -> Ok(Nil)
  }
  let written =
    store.query(ledger, fn(db) {
      operations.finish_compaction_in(
        db,
        id,
        compaction_action.receipt(
          id,
          target,
          wire.CompactionReceiptStateCompleted,
          None,
        ),
      )
    })
  let assert Ok(_) = case refused {
    True ->
      store.query(ledger, fn(db) {
        albedo_sqlite.exec("DROP TRIGGER refuse_terminal", on: db)
      })
    False -> Ok(Nil)
  }
  written
}

fn step(ledger: store.Store, now: Int, model: Model, op: Op) -> Model {
  case op {
    Admit(index, target, strategy, expired) ->
      admit_compaction(ledger, now, model, index, target, strategy, expired)
    Finish(index, refused) ->
      finish_compaction(ledger, now, model, index, refused)
    Interrupt(target) -> {
      let target = session(target)
      let assert Ok(_) =
        store.query(ledger, fn(db) {
          operations.interrupt_compactions_in(db, target)
        })
      Model(
        dict.map_values(model.receipts, fn(_, receipt) {
          case receipt.active && receipt.target == target {
            True -> Receipt(..receipt, state: "interrupted", active: False)
            False -> receipt
          }
        }),
      )
    }
  }
}

fn admit_compaction(
  ledger: store.Store,
  now: Int,
  model: Model,
  index: Int,
  target: Int,
  strategy: String,
  expired: Bool,
) -> Model {
  let minted = case expired {
    True -> now - 8 * 86_400_000
    False -> now
  }
  let id = identity(minted, index)
  let target = session(target)
  let result = admit(ledger, id, target, strategy)
  case dict.get(model.receipts, id) {
    Ok(receipt) -> {
      // An existing receipt wins over every other check.
      case receipt.target == target && receipt.strategy == strategy {
        True -> result |> should.equal(Ok(False))
        False -> result |> should.equal(Error(refusal.IdConflict))
      }
      model
    }
    Error(Nil) -> {
      let busy =
        dict.values(model.receipts)
        |> list.any(fn(receipt) { receipt.active && receipt.target == target })
      case expired, busy {
        True, _ -> {
          result |> should.equal(Error(refusal.IdExpired))
          model
        }
        False, True -> {
          let assert Error(refusal.Busy(_)) = result
          model
        }
        False, False -> {
          result |> should.equal(Ok(True))
          Model(dict.insert(
            model.receipts,
            id,
            Receipt(target, strategy, "running", True),
          ))
        }
      }
    }
  }
}

fn finish_compaction(
  ledger: store.Store,
  now: Int,
  model: Model,
  index: Int,
  refused: Bool,
) -> Model {
  let id = identity(now, index)
  let target = case dict.get(model.receipts, id) {
    Ok(receipt) -> receipt.target
    Error(Nil) -> session(0)
  }
  let written = finish(ledger, id, target, refused)
  case dict.get(model.receipts, id), refused {
    Ok(Receipt(active: True, ..) as receipt), False -> {
      written |> should.equal(Ok(Nil))
      Model(dict.insert(
        model.receipts,
        id,
        Receipt(..receipt, state: "completed", active: False),
      ))
    }
    Ok(Receipt(active: True, ..)), True -> {
      // Refused: the receipt still runs and holds the session.
      let assert Error(_) = written
      model
    }
    _, _ -> {
      // Nothing is running under this identity: the write changes
      // nothing, refused or not.
      model
    }
  }
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn receipts_follow_admission_terminal_writes_and_interruption_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  use ops <- albedo_property.run(
    100,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(1, 14)),
  )
  let ledger = ledger()
  let now = albedo_clock.system_ms()
  list.fold(ops, Model(dict.new()), fn(model, op) {
    let model = step(ledger, now, model, op)
    list.each(int_range(4), fn(index) {
      list.each([now, now - 8 * 86_400_000], fn(minted) {
        let id = identity(minted, index)
        stored(ledger, id)
        |> should.equal(dict.get(model.receipts, id) |> option.from_result)
      })
    })
    model
  })
  assert store.close(ledger) == Ok(Nil)
}

/// At most 64 compactions run at once, across every session.
pub fn admission_is_capped_across_sessions_test() -> Nil {
  let ledger = ledger()
  let now = albedo_clock.system_ms()
  list.each(int_range(64), fn(index) {
    admit(
      ledger,
      identity(now, index),
      "cap-" <> int.to_string(index),
      "rolling",
    )
    |> should.equal(Ok(True))
  })
  let assert Error(refusal.Busy(_)) =
    admit(ledger, identity(now, 64), "cap-64", "rolling")
  let assert Ok(_) = finish(ledger, identity(now, 0), "cap-0", False)
  admit(ledger, identity(now, 64), "cap-64", "rolling")
  |> should.equal(Ok(True))
  assert store.close(ledger) == Ok(Nil)
}

fn int_range(count: Int) -> List(Int) {
  list.repeat(Nil, count) |> list.index_map(fn(_, index) { index })
}

/// A compaction that ends after its owner died keeps the interrupted
/// receipt: the late terminal write changes nothing.
pub fn a_late_terminal_write_leaves_an_interrupted_receipt_test() -> Nil {
  let ledger = ledger()
  let id = identity(albedo_clock.system_ms(), 9)
  admit(ledger, id, session(0), "rolling") |> should.equal(Ok(True))
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      operations.interrupt_compactions_in(db, session(0))
    })
  let assert Ok(_) = finish(ledger, id, session(0), False)
  stored(ledger, id)
  |> should.equal(Some(Receipt(session(0), "rolling", "interrupted", False)))
  assert store.close(ledger) == Ok(Nil)
}
