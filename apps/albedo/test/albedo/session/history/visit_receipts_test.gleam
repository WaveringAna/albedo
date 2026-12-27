//// Visit receipts (`session_configuration.visit`, the `recordVisit` route).
////
//// The contract (docs/http-sessions.md, `recordVisit` in docs/openapi.yaml):
//// a new visit identity counts one opening and records the count it
//// reached; the same identity again returns that count and counts nothing,
//// even after later visits, a store reopen, or the session's deletion; the
//// identity under another session is a conflict that counts nothing; an
//// invalid or expired identity counts nothing; a missing session is not
//// found.
////
//// Defects: a replay that counts again (a lost acknowledgement retried by
//// the client), a replay that answers the current count instead of its
//// own, a receipt reused across sessions, a deletion or a restart that
//// drops receipts, and a refused visit that still counts. Generated
//// histories over two sessions, a missing one, and four identities replay
//// against the store and a map, with the store closed and reopened between
//// operations; the end-to-end suite could only try a few orders.

import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/support/uuid
import albedo_bytes/digest
import albedo_clock
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/string
import qcheck.{type Generator}
import sqlight

type Identity {
  /// One of four identities shared by the whole history.
  Known(Int)
  /// A well-formed identity older than the retention window.
  Expired
  Malformed
}

type Op {
  /// Session 0 and 1 exist until deleted; 2 never does.
  Visit(session: Int, identity: Identity)
  Delete(session: Int)
  Reopen
}

type Model {
  Model(
    opens: Dict(Int, Int),
    receipts: Dict(Int, #(Int, Int)),
    events: Dict(String, Int),
  )
}

fn op() -> Generator(Op) {
  let session = qcheck.bounded_int(0, 2)
  let identity =
    qcheck.from_weighted_generators(
      #(8, qcheck.map(qcheck.bounded_int(0, 3), Known)),
      [
        #(1, qcheck.return(Expired)),
        #(1, qcheck.return(Malformed)),
      ],
    )
  qcheck.from_weighted_generators(#(10, qcheck.map2(session, identity, Visit)), [
    #(1, qcheck.map(qcheck.bounded_int(0, 1), Delete)),
    #(2, qcheck.return(Reopen)),
  ])
}

pub fn visits_count_once_per_identity_and_keep_their_receipt_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use history <- albedo_property.run(
    60,
    albedo_property.sequence([#(1, op())], 1, 40),
  )
  let path = "/tmp/albedo-visit-receipts-" <> uuid.v7() <> ".db"
  let #(ledger, _) = replay(open(path), path, history)
  assert store.close(ledger) == Ok(Nil)
  let _ = delete_file(path)
  Nil
}

/// A visit to a session that does not exist answered `Unavailable`, which
/// the route sends as a retryable 503, so a client retried a visit that
/// could never count. It is not found, and records no receipt.
pub fn a_visit_to_a_missing_session_is_not_found_test() -> Nil {
  let path = "/tmp/albedo-visit-receipts-" <> uuid.v7() <> ".db"
  let ledger = open(path)
  let session = uuid.v7()
  let visit = uuid.v7()
  assert config.visit(ledger, session, visit) == Error(refusal.SessionNotFound)
  create(ledger, session)
  let assert Ok(#(config.Visit(_, _, 1), True)) =
    config.visit(ledger, session, visit)
  assert store.close(ledger) == Ok(Nil)
  let _ = delete_file(path)
  Nil
}

/// One history on its own sessions and identities.
fn replay(
  ledger: store.Store,
  path: String,
  history: List(Op),
) -> #(store.Store, Model) {
  let sessions = list.repeat(Nil, 3) |> list.map(fresh_id)
  let identities = list.repeat(Nil, 4) |> list.map(fresh_id)
  list.each([0, 1], fn(index) { create(ledger, at(sessions, index)) })
  let model = Model(dict.from_list([#(0, 0), #(1, 0)]), dict.new(), dict.new())
  list.fold(history, #(ledger, model), fn(state, op) {
    let #(ledger, model) = state
    let #(ledger, model) = case op {
      Reopen -> {
        assert store.close(ledger) == Ok(Nil)
        #(open(path), count(model, "reopen"))
      }
      Delete(index) -> {
        case dict.has_key(model.opens, index) {
          True -> delete(ledger, at(sessions, index))
          False -> Nil
        }
        #(ledger, Model(..model, opens: dict.delete(model.opens, index)))
      }
      Visit(index, identity) -> {
        #(
          ledger,
          record_visit(
            ledger,
            model,
            at(sessions, index),
            identities,
            index,
            identity,
          ),
        )
      }
    }
    // Every living session's count is what the model says, after every step.
    dict.each(model.opens, fn(index, opens) {
      assert opens_of(ledger, at(sessions, index)) == opens
        as { "opens of session " <> int.to_string(index) }
    })
    #(ledger, model)
  })
}

fn record_visit(
  ledger: store.Store,
  model: Model,
  session: String,
  identities: List(String),
  index: Int,
  identity: Identity,
) -> Model {
  let id = case identity {
    Known(k) -> at(identities, k)
    Expired -> expired_id()
    Malformed -> "visit-" <> session
  }
  let got = config.visit(ledger, session, id)
  let #(expected, model) = expect(model, index, identity, got)
  assert got == expected
    as {
      string.inspect(Visit(index, identity))
      <> " answered "
      <> string.inspect(got)
    }
  model
}

/// What the contract answers for a visit, and the model after it.
fn expect(
  model: Model,
  index: Int,
  identity: Identity,
  got: Result(#(config.Visit, Bool), refusal.Refusal),
) -> #(Result(#(config.Visit, Bool), refusal.Refusal), Model) {
  let echo_ = fn(opens) {
    case got {
      Ok(#(visit, _)) -> config.Visit(visit.visit_id, visit.session_id, opens)
      Error(_) -> config.Visit("", "", opens)
    }
  }
  case identity {
    Expired -> #(Error(refusal.IdExpired), model)
    Malformed -> #(Error(refusal.IdInvalid), model)
    Known(k) ->
      case dict.get(model.receipts, k) {
        Ok(#(owner, opens)) if owner == index -> {
          let event = case dict.has_key(model.opens, index) {
            True -> "replay"
            False -> "replay after delete"
          }
          #(Ok(#(echo_(opens), False)), count(model, event))
        }
        Ok(_) -> #(Error(refusal.IdConflict), count(model, "conflict"))
        Error(Nil) ->
          case dict.get(model.opens, index) {
            Ok(opens) -> #(
              Ok(#(echo_(opens + 1), True)),
              Model(
                ..count(model, "fresh"),
                opens: dict.insert(model.opens, index, opens + 1),
                receipts: dict.insert(model.receipts, k, #(index, opens + 1)),
              ),
            )
            Error(Nil) -> #(Error(refusal.SessionNotFound), model)
          }
      }
  }
}

fn count(model: Model, event: String) -> Model {
  Model(
    ..model,
    events: dict.upsert(model.events, event, fn(n) { option.unwrap(n, 0) + 1 }),
  )
}

// ---- store ---------------------------------------------------------------

fn open(path: String) -> store.Store {
  // The extensions table belongs to the extension runtime, which a
  // configuration read joins.
  let assert Ok(ledger) =
    store_fixture.start_with_schema(
      path,
      "CREATE TABLE IF NOT EXISTS session_extensions(session TEXT NOT NULL,name TEXT NOT NULL,enabled INTEGER NOT NULL,PRIMARY KEY(session,name));",
      core_store.tables(),
    )
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  ledger
}

fn create(ledger: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "visited",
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
  Nil
}

/// Deletes the session as the deletion route does: a claim, then the
/// claimed removal of its records.
fn delete(ledger: store.Store, id: String) -> Nil {
  let assert Ok(current) = store.snapshot(ledger, config.read_in(_, id))
  let assert Ok(claim) =
    family.claim_deletion(
      ledger,
      family.DeletionRequest(
        id,
        current.revision,
        current.family.revision,
        False,
      ),
      uuid.v7(),
      albedo_clock.monotonic_ms() + 10_000,
    )
  let assert Ok(Nil) = conversation.delete_claimed(ledger, id, claim, [])
  Nil
}

fn opens_of(ledger: store.Store, id: String) -> Int {
  let assert Ok([opens]) =
    store_fixture.read(
      ledger,
      "SELECT opens FROM sessions WHERE id=?",
      [sqlight.text(id)],
      { decode.field(0, decode.int, decode.success) },
    )
  opens
}

/// A UUIDv7 stamped nine days ago, past the seven-day retention.
fn expired_id() -> String {
  let timestamp = albedo_clock.system_ms() - 9 * 86_400_000
  let assert <<a:size(12), b:size(62), _:size(6)>> =
    crypto.strong_random_bytes(10)
  let hex =
    digest.hex(<<
      timestamp:size(48),
      7:size(4),
      a:size(12),
      2:size(2),
      b:size(62),
    >>)
  string.slice(hex, 0, 8)
  <> "-"
  <> string.slice(hex, 8, 4)
  <> "-"
  <> string.slice(hex, 12, 4)
  <> "-"
  <> string.slice(hex, 16, 4)
  <> "-"
  <> string.slice(hex, 20, 12)
}

fn at(values: List(String), index: Int) -> String {
  let assert Ok(value) = list.drop(values, index) |> list.first
  value
}

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Result(Nil, Nil)

fn fresh_id(_: Nil) -> String {
  uuid.v7()
}
