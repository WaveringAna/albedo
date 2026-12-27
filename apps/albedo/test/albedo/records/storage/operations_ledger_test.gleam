//// Identified input admission (`storage/operations`) against a model of
//// robot-docs/operations.md "Ownership and atomicity" and
//// docs/http-sessions.md "Input admission and outcomes".
////
//// An id names one intent: a repeat with the same fingerprint, kind and
//// target answers the original receipt, accepted or rejected, without new
//// rows; a different fingerprint or target is `id_conflict`. An admission
//// commits its receipt and its inbox row together or neither, so a store
//// that refuses either write leaves nothing behind. Pending inputs wait in
//// acceptance order; cancellation (all, or through an acceptance order)
//// makes them terminal and removes them from the queue; retention prunes
//// terminal receipts only, never pending ones.
////
//// The end-to-end tests forced these through a daemon with SQLite triggers
//// and restarts. The ledger runs in process on an in-memory store with the
//// same triggers, and the full operations table and each session's queue
//// are compared with the model after every step.

import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/operations
import albedo/records/storage/submission
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/support/store_fixture
import albedo_clock
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

type Op {
  /// Admit input `id` with intent `fingerprint` to session `target`; the
  /// store refuses the receipt or the inbox row when `fault` says so.
  Admit(id: Int, fingerprint: Int, target: Int, fault: Fault)
  Reject(id: Int, fingerprint: Int, target: Int)
  /// Cancel every waiting input; the store refuses the write when `refused`.
  Cancel(target: Int, refused: Bool)
  CancelThrough(target: Int, order: Int)
  /// Retention runs a week and a day later; pruned ids are never used again.
  Prune
}

type Fault {
  NoFault
  ReceiptRefused
  InboxRefused
}

type Receipt {
  Receipt(
    fingerprint: Int,
    target: Int,
    status: String,
    delivery: Option(String),
    order: Option(Int),
  )
}

type Model {
  Model(
    receipts: Dict(Int, Receipt),
    /// Each session's waiting ids, in acceptance order.
    queues: Dict(Int, List(Int)),
    orders: Dict(Int, Int),
    pruned: List(Int),
  )
}

fn op() -> Generator(Op) {
  let id = qcheck.bounded_int(0, 4)
  let fingerprint = qcheck.bounded_int(0, 1)
  let target = qcheck.bounded_int(0, 1)
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map4(
        id,
        fingerprint,
        target,
        qcheck.from_weighted_generators(#(4, qcheck.return(NoFault)), [
          #(1, qcheck.return(ReceiptRefused)),
          #(1, qcheck.return(InboxRefused)),
        ]),
        Admit,
      ),
    ),
    [
      #(2, qcheck.map3(id, fingerprint, target, Reject)),
      #(2, qcheck.map2(target, qcheck.bool(), Cancel)),
      #(1, qcheck.map2(target, qcheck.bounded_int(0, 4), CancelThrough)),
      #(1, qcheck.return(Prune)),
    ],
  )
}

/// A lowercase UUIDv7 minted now, one per index.
fn identity(base: Int, index: Int) -> String {
  let hex = string.pad_start(int.to_base16(base), 12, "0") |> string.lowercase
  string.slice(hex, 0, 8)
  <> "-"
  <> string.slice(hex, 8, 4)
  <> "-7000-8000-"
  <> string.pad_start(int.to_string(index), 12, "0")
}

fn session(target: Int) -> String {
  "ledger-" <> int.to_string(target)
}

fn request(
  base: Int,
  id: Int,
  fingerprint: Int,
  target: Int,
) -> operations.Request {
  operations.Request(
    identity(base, id),
    "fingerprint-" <> int.to_string(fingerprint),
    operations.Message,
    session(target),
    None,
  )
}

fn ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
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

pub fn admissions_follow_the_ledger_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use operations <- albedo_property.run(
    150,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 30)),
  )
  let ledger = ledger()
  let base = albedo_clock.system_ms()
  let model = Model(dict.new(), dict.new(), dict.new(), [])
  let _ =
    list.fold(operations, model, fn(model, operation) {
      let model = step(ledger, base, model, operation)
      assert stored(ledger, base) == model.receipts
      list.each([0, 1], fn(target) {
        assert queued(ledger, base, target)
          == result_unwrap(dict.get(model.queues, target), [])
      })
      model
    })
  assert store.close(ledger) == Ok(Nil)
}

fn step(ledger: store.Store, base: Int, model: Model, operation: Op) -> Model {
  case operation {
    Admit(id, fingerprint, target, fault) ->
      case list.contains(model.pruned, id) {
        True -> model
        False -> admit(ledger, base, model, id, fingerprint, target, fault)
      }
    Reject(id, fingerprint, target) ->
      reject_request(ledger, base, model, id, fingerprint, target)
    Cancel(target, refused) ->
      cancel_requests(ledger, base, model, target, refused)
    CancelThrough(target, order) ->
      cancel_through(ledger, base, model, target, order)
    Prune -> {
      let assert Ok(Nil) =
        operations.prune_at(ledger, base + operations.retention_ms + 86_400_000)
      let #(gone, kept) =
        dict.to_list(model.receipts)
        |> list.partition(fn(pair) { { pair.1 }.delivery != Some("pending") })
      Model(
        ..model,
        receipts: dict.from_list(kept),
        pruned: list.append(model.pruned, list.map(gone, fn(pair) { pair.0 })),
      )
    }
  }
}

fn reject_request(
  ledger: store.Store,
  base: Int,
  model: Model,
  id: Int,
  fingerprint: Int,
  target: Int,
) -> Model {
  case list.contains(model.pruned, id) {
    True -> model
    False -> {
      let outcome =
        operations.reject(
          ledger,
          request(base, id, fingerprint, target),
          operations.Rejection(429, "queue_full", "the queue is full"),
        )
      case dict.get(model.receipts, id) {
        Ok(receipt) -> {
          replayed(outcome, receipt, fingerprint, target)
          model
        }
        Error(Nil) -> {
          let assert Ok(operations.Receipt(status: operations.Rejected, ..)) =
            outcome
          let receipt = Receipt(fingerprint, target, "rejected", None, None)
          Model(..model, receipts: dict.insert(model.receipts, id, receipt))
        }
      }
    }
  }
}

fn cancel_requests(
  ledger: store.Store,
  base: Int,
  model: Model,
  target: Int,
  refused: Bool,
) -> Model {
  case refused {
    True -> {
      let assert Ok(Nil) =
        store.query(ledger, fn(db) {
          albedo_sqlite.exec(
            "CREATE TRIGGER refuse BEFORE UPDATE ON operations WHEN NEW.delivery='cancelled' BEGIN SELECT RAISE(ABORT,'store refused'); END",
            on: db,
          )
        })
      Nil
    }
    False -> Nil
  }
  let cancelled = operations.cancel(ledger, session(target))
  let waiting = result_unwrap(dict.get(model.queues, target), [])
  case refused {
    True -> {
      let assert Ok(Nil) =
        store.query(ledger, fn(db) {
          albedo_sqlite.exec("DROP TRIGGER refuse", on: db)
        })
      // A refused cancellation leaves every input waiting, unless there
      // was nothing to cancel.
      case waiting {
        [] -> {
          let assert Ok([]) = cancelled
          model
        }
        _ -> {
          let assert Error(_) = cancelled
          model
        }
      }
    }
    False -> {
      let assert Ok(ids) = cancelled
      assert list.sort(ids, string.compare)
        == list.sort(list.map(waiting, identity(base, _)), string.compare)
      cancel(model, target, waiting)
    }
  }
}

fn cancel_through(
  ledger: store.Store,
  base: Int,
  model: Model,
  target: Int,
  order: Int,
) -> Model {
  let waiting = result_unwrap(dict.get(model.queues, target), [])
  let through =
    list.filter(waiting, fn(id) {
      case dict.get(model.receipts, id) {
        Ok(Receipt(order: Some(at), ..)) -> at <= order
        _ -> False
      }
    })
  let assert Ok(ids) = operations.cancel_through(ledger, session(target), order)
  assert ids == list.map(through, identity(base, _))
  cancel(model, target, through)
}

fn admit(
  ledger: store.Store,
  base: Int,
  model: Model,
  id: Int,
  fingerprint: Int,
  target: Int,
  fault: Fault,
) -> Model {
  let trigger = case fault {
    NoFault -> None
    ReceiptRefused -> Some("operations")
    InboxRefused -> Some("mail")
  }
  option.map(trigger, fn(table) {
    let assert Ok(Nil) =
      store.query(ledger, fn(db) {
        albedo_sqlite.exec(
          "CREATE TRIGGER refuse BEFORE INSERT ON "
            <> table
            <> " BEGIN SELECT RAISE(ABORT,'store refused'); END",
          on: db,
        )
      })
  })
  let outcome = submit_pending(ledger, base, id, fingerprint, target)
  option.map(trigger, fn(_) {
    let assert Ok(Nil) =
      store.query(ledger, fn(db) {
        albedo_sqlite.exec("DROP TRIGGER refuse", on: db)
      })
  })
  case dict.get(model.receipts, id) {
    Ok(receipt) -> {
      replayed(outcome, receipt, fingerprint, target)
      model
    }
    Error(Nil) ->
      case fault {
        // Neither the receipt nor the row: the comparison after this step
        // checks the store is as it was.
        ReceiptRefused | InboxRefused -> {
          let assert Error(_) = outcome
          model
        }
        NoFault -> {
          let assert Ok(operations.Receipt(status: operations.Accepted, ..)) =
            outcome
          let order = result_unwrap(dict.get(model.orders, target), 0) + 1
          let receipt =
            Receipt(
              fingerprint,
              target,
              "accepted",
              Some("pending"),
              Some(order),
            )
          Model(
            ..model,
            receipts: dict.insert(model.receipts, id, receipt),
            orders: dict.insert(model.orders, target, order),
            queues: dict.insert(
              model.queues,
              target,
              list.append(result_unwrap(dict.get(model.queues, target), []), [
                id,
              ]),
            ),
          )
        }
      }
  }
}

fn submit_pending(
  ledger: store.Store,
  base: Int,
  id: Int,
  fingerprint: Int,
  target: Int,
) -> Result(operations.Receipt, refusal.Refusal) {
  let request = request(base, id, fingerprint, target)
  let submission =
    submission.Submission(
      "input " <> int.to_string(id),
      "input " <> int.to_string(id),
      "",
      submission.Chat,
      [],
      Some(request.id),
      Some(request.id),
      None,
      [],
      None,
    )

  store.query(ledger, fn(db) {
    store.transaction_with(db, refusal.Unavailable, fn() {
      operations.admit_pending_in(
        db,
        request,
        fn(db) {
          case inbox.insert(db, session(target), "you", submission) {
            Ok(True) -> Ok(Nil)
            Ok(False) -> Error(refusal.QueueFull)
            Error(error) -> Error(refusal.Unavailable(error))
          }
        },
        202,
        "",
      )
    })
  })
}

/// A repeat of a known id: the same intent replays the receipt, another is
/// `id_conflict`.
fn replayed(
  outcome: Result(operations.Receipt, refusal.Refusal),
  receipt: Receipt,
  fingerprint: Int,
  target: Int,
) -> Nil {
  case receipt.fingerprint == fingerprint && receipt.target == target {
    True -> {
      let assert Ok(found) = outcome
      assert operations.status_name(found.status) == receipt.status
    }
    False -> {
      assert outcome == Error(refusal.IdConflict)
    }
  }
}

fn cancel(model: Model, target: Int, ids: List(Int)) -> Model {
  let receipts =
    list.fold(ids, model.receipts, fn(receipts, id) {
      case dict.get(receipts, id) {
        Ok(receipt) ->
          dict.insert(
            receipts,
            id,
            Receipt(..receipt, delivery: Some("cancelled")),
          )
        Error(Nil) -> receipts
      }
    })
  let waiting =
    result_unwrap(dict.get(model.queues, target), [])
    |> list.filter(fn(id) { !list.contains(ids, id) })
  Model(
    ..model,
    receipts: receipts,
    queues: dict.insert(model.queues, target, waiting),
  )
}

/// Every receipt in the store, as the model spells it, by id index.
fn stored(ledger: store.Store, base: Int) -> Dict(Int, Receipt) {
  let assert Ok(rows) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT id,fingerprint,target,status,delivery,acceptance_order FROM operations",
        on: db,
        with: [],
        expecting: {
          use id <- decode.field(0, decode.string)
          use fingerprint <- decode.field(1, decode.string)
          use target <- decode.field(2, decode.string)
          use status <- decode.field(3, decode.string)
          use delivery <- decode.field(4, decode.optional(decode.string))
          use order <- decode.field(5, decode.optional(decode.int))
          decode.success(#(id, fingerprint, target, status, delivery, order))
        },
      )
    })
  list.map(rows, fn(row) {
    let #(id, fingerprint, target, status, delivery, order) = row
    let assert Ok(index) = int.parse(string.drop_start(id, 24))
    let assert Ok(fingerprint) =
      int.parse(string.drop_start(fingerprint, string.length("fingerprint-")))
    let assert Ok(target) =
      int.parse(string.drop_start(target, string.length("ledger-")))
    let _ = base
    #(index, Receipt(fingerprint, target, status, delivery, order))
  })
  |> dict.from_list
}

/// The ids waiting in a session's queue with a pending receipt, in order.
fn queued(ledger: store.Store, base: Int, target: Int) -> List(Int) {
  let assert Ok(pending) = operations.pending(ledger, session(target))
  list.map(pending, fn(item) {
    let assert Ok(index) = int.parse(string.drop_start(item.id, 24))
    let _ = base
    index
  })
}

fn result_unwrap(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}
