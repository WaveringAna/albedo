//// A ready import goes live through `activate`, and an activation that stopped
//// part way (a failed batch, a restart) is finished by `resume` or another
//// `activate` without applying anything twice (robot-docs/workspaces.md,
//// "Moving a session"). A defect here leaves a half-imported session visible,
//// or duplicates or loses rows. The model is the transfer's state and whether
//// the session is live; the oracle for a live session is its transcript as
//// the source reads it.
////
//// Failures are injected the way the end-to-end tests did, with an SQLite
//// trigger that aborts the k-th transcript insert, so no production seam is
//// needed. The target holds sessions of its own, so imported rows land
//// above its numbers.

import albedo/records/history/conversation
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers.{
  type Status, Active, Importing, Ready, Refusal,
}
import albedo/support/store_fixture
import albedo/support/stored_rows
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

type Op {
  Activate
  /// A restart: the daemon resumes every activation left mid-way.
  Resume
}

type Case {
  Case(
    texts: List(String),
    own: List(String),
    /// The transcript insert, counted from the first activation, that
    /// fails until the next operation.
    fail_at: option.Option(Int),
    ops: List(Op),
  )
}

/// What the model expects of the import.
type State {
  Waiting
  Stopped
  Live
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn activation_and_resume_follow_the_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  let assert Ok(_) =
    store.query(target.ledger, albedo_sqlite.exec(
      "CREATE TABLE injected(n INTEGER, armed INTEGER); INSERT INTO injected VALUES(0, 0);
       CREATE TRIGGER injected_failure BEFORE INSERT ON transcript
       WHEN (SELECT armed FROM injected) = 1
       BEGIN
         UPDATE injected SET n = n - 1;
         SELECT RAISE(ABORT, 'injected failure') WHERE (SELECT n FROM injected) < 0;
       END",
      on: _,
    ))
  activation_cases(source, target)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn activation_cases(source: Daemon, target: Daemon) -> Nil {
  // Each case runs whole transfers, so the gate runs few;
  // test/discovery.sh runs many more.
  use case_ <- albedo_property.run(8, case_())
  let id = transfer_pair.transfer_id()
  let moved = "moved-" <> id
  transfer_pair.session(source, moved, "/source", case_.texts)
  // The target's own sessions, which every outcome leaves as they were.
  let own =
    list.index_map(case_.own, fn(text, index) {
      let session = "own-" <> int.to_string(index) <> "-" <> id
      transfer_pair.session(target, session, "/here", [text])
      session
    })
  let own_before = list.map(own, texts(target, _))
  let assert Ok(manifest) =
    transfers.export(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      id,
      moved,
    )
  let assert Ok(_) =
    transfers.stage(
      target.ledger,
      target.home,
      transfer_pair.adapters(target),
      [],
      id,
      transfers.encode_manifest(manifest),
      "/destination",
    )
  // Staging refuses activation until every segment is verified.
  let assert Error(Refusal(code: "transfer_state", ..)) = activate(target, id)
  let _ =
    list.index_map(
      transfer_pair.exported_segments(source, id, manifest),
      fn(segment, index) {
        transfers.receive(target.ledger, target.home, id, index, 0, segment)
      },
    )
  let assert Ok(_) = transfers.ready(target.ledger, target.home, id)
  arm(target, case_.fail_at)
  // The armed insert fails only if the import reaches it.
  let fails = case case_.fail_at {
    Some(k) -> k < list.length(case_.texts)
    None -> False
  }
  let final =
    list.index_fold(case_.ops, Waiting, fn(state, op, index) {
      let state = step(target, id, state, op, fails && index == 0)
      disarm(target)
      check(target, moved, state, case_.texts)
      assert list.map(own, texts(target, _)) == own_before
      state
    })
  let _ = final
  Nil
}

fn step(
  target: Daemon,
  id: String,
  state: State,
  op: Op,
  fails: Bool,
) -> State {
  case op, state {
    Activate, Live -> {
      let assert Ok(_) = activate(target, id)
      outcome(target, id, Live)
    }
    Activate, _ -> {
      let assert Ok(_) = activate(target, id)
      outcome(target, id, case fails {
        True -> Stopped
        False -> Live
      })
    }
    Resume, _ -> resume_transfer(target, id, state)
  }
}

fn resume_transfer(target: Daemon, id: String, state: State) -> State {
  let assert Ok(Nil) =
    transfers.resume(
      target.ledger,
      target.home,
      transfer_pair.adapters(target),
      ignore,
    )
  case state {
    // An activation that stopped on a failure resumes to the end.
    Stopped -> outcome(target, id, Live)
    Waiting | Live -> {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      assert status.state
        == case state {
          Waiting -> Ready
          Live -> Active
          Stopped -> Active
        }
      state
    }
  }
}

/// The session is live with exactly the source's rows once the import is
/// active. A stopped import's session is held at stage `importing`, which
/// every reader skips; a waiting one has no row at all.
fn check(
  target: Daemon,
  moved: String,
  state: State,
  source: List(String),
) -> Nil {
  case state, stage(target, moved) {
    Live, [stage] -> {
      assert stage != "importing"
      assert texts(target, moved) == source
      let _seqs = stored_rows.compressed(target.ledger)
      Nil
    }
    Stopped, [] | Stopped, ["importing"] -> Nil
    Waiting, [] -> {
      assert rows(target, moved) == 0
    }
    _, found ->
      panic as {
        "the session's stage differs from the model: "
        <> string.inspect(#(state, found))
      }
  }
}

fn stage(daemon: Daemon, session: String) -> List(String) {
  let assert Ok(found) =
    store.query(daemon.ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT stage FROM sessions WHERE id=?",
        on: db,
        with: [sqlight.text(session)],
        expecting: decode.field(0, decode.string, decode.success),
      )
    })
  found
}

/// Waits for the import to reach `expected`: live or stopped with its failure
/// in the status. A stopped import keeps reporting its last failure while it
/// resumes, so only the expected state ends the wait.
fn outcome(target: Daemon, id: String, expected: State) -> State {
  wait(target, id, expected, 4000)
}

fn wait(target: Daemon, id: String, expected: State, tries: Int) -> State {
  let found =
    poll.until(tries * 5, 5, fn() {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      case status {
        transfers.Status(state: Active, ..) -> Ok(Live)
        transfers.Status(state: Importing, error: Some(_), ..)
          if expected == Stopped
        -> Ok(Stopped)
        _ -> Error(Nil)
      }
    })
  case found {
    Ok(state) -> {
      assert state == expected
      state
    }
    Error(Nil) -> {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      panic as {
        "the import did not reach the expected state: "
        <> string.inspect(#(expected, status))
      }
    }
  }
}

fn activate(target: Daemon, id: String) -> Result(Status, transfers.Refusal) {
  transfers.activate(
    target.ledger,
    target.home,
    transfer_pair.adapters(target),
    id,
    [],
    transfer_pair.no_family,
    ignore,
  )
}

fn arm(target: Daemon, fail_at: option.Option(Int)) -> Nil {
  case fail_at {
    None -> disarm(target)
    Some(k) -> {
      let assert Ok(_) =
        store_fixture.write(
          target.ledger,
          "UPDATE injected SET n=" <> int.to_string(k) <> ", armed=1",
          [],
        )
      Nil
    }
  }
}

fn disarm(target: Daemon) -> Nil {
  let assert Ok(_) =
    store_fixture.write(target.ledger, "UPDATE injected SET armed=0", [])
  Nil
}

fn texts(daemon: Daemon, session: String) -> List(String) {
  let assert Ok(entries) = conversation.load_entries(daemon.ledger, session)
  list.filter_map(entries, fn(entry) {
    case entry.input {
      types.User(text) -> Ok(text)
      _ -> Error(Nil)
    }
  })
}

fn rows(daemon: Daemon, session: String) -> Int {
  let assert Ok([n]) =
    store.query(daemon.ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT count(*) FROM transcript WHERE session=?",
        on: db,
        with: [sqlight_text(session)],
        expecting: int_decoder(),
      )
    })
  n
}

fn ignore(_session: String) -> Nil {
  Nil
}

fn case_() -> Generator(Case) {
  // Odd rows are long enough to be compressed.
  let text =
    qcheck.map(qcheck.bounded_int(0, 9), fn(n) {
      string.repeat("row " <> int.to_string(n), 1 + n % 2 * 200)
    })
  let op =
    qcheck.from_weighted_generators(#(3, qcheck.return(Activate)), [
      #(2, qcheck.return(Resume)),
    ])
  use texts <- qcheck.bind(qcheck.generic_list(text, qcheck.bounded_int(0, 5)))
  use own <- qcheck.bind(qcheck.generic_list(text, qcheck.bounded_int(0, 3)))
  use fail_at <- qcheck.bind(qcheck.option_from(qcheck.bounded_int(0, 5)))
  // Every case activates first, the only operation the armed failure can
  // stop, so what follows a stopped import is generated often.
  use ops <- qcheck.map(qcheck.generic_list(op, qcheck.bounded_int(0, 3)))
  Case(texts:, own:, fail_at:, ops: [Activate, ..ops])
}

fn sqlight_text(text: String) -> sqlight.Value {
  sqlight.text(text)
}

fn int_decoder() -> decode.Decoder(Int) {
  decode.field(0, decode.int, decode.success)
}
