//// The source's move driver (robot-docs/workspaces.md, "Move phases")
//// carries a session through checking, exporting, copying and activating to
//// its checklist in one staging call, the segments, and one activation. A
//// call lost on the way out or back, or the source daemon stopping at any
//// call, resumes from the recorded phase and still makes the session live
//// on the target exactly once. A defect adds round trips, applies a row
//// twice, leaves a move stuck, or goes on against a target that speaks
//// another protocol or can't run the session. The target is an in-process
//// daemon answering through its own transfer routes (`move_relay`).

import albedo/http/transfer/http_transfers
import albedo/records/transfer/move_relay.{
  type Call, type Fate, Altered, Answered, Call, Instead, LostAfter, LostBefore,
  StopsAfter, StopsBefore,
}
import albedo/records/transfer/moves
import albedo/records/transfer/relays
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers
import albedo/session/registry/child_models
import albedo/support/store_fixture
import albedo_file
import albedo_sdk/transfer
import albedo_wire/transfers as wire
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import sqlight

const texts = ["hello", "the cache key is the prefix hash", "ship it"]

pub fn a_move_stages_once_sends_the_segments_and_activates_once_test() -> Nil {
  use source, target, id <- pair
  let log = process.new_subject()
  drive(source, id, connect(target, log, fn(_, _) { Answered }))
  let move = settled(source, id)
  assert move.state == moves.Checklist
  assert move.target_session == Some("s")
  assert move.target_home == Some(target.home)
  assert transcript(target) == texts
  let calls = move_relay.calls(log)
  let imports = "/transfers/" <> id <> "/import"
  let assert [Call("PUT", staged), ..rest] = calls
  assert staged == imports
  let assert [Call("POST", activated), ..segments] = list.reverse(rest)
  assert activated == imports <> "/activate"
  assert segments != []
  assert list.all(segments, fn(call) {
    call.method == "PUT"
    && string.starts_with(call.path, imports <> "/segments/")
  })
}

/// A connection dropped at any call, before the target saw it or after it
/// answered, is reached again and the move goes on from what the target
/// holds.
pub fn a_call_lost_either_way_is_made_again_test() -> Nil {
  let made = clean_calls()
  list.each(numbered(made), fn(n) {
    list.each([LostBefore, LostAfter], fn(lost) {
      use source, target, id <- pair
      let log = process.new_subject()
      drive(source, id, connect(target, log, once(n, lost)))
      let move = settled(source, id)
      assert move.state == moves.Checklist
        as { "call " <> int.to_string(n) <> ": " <> string.inspect(move) }
      assert transcript(target) == texts
    })
  })
}

/// The source daemon stopping at any call, before or after the target
/// answered, leaves the move in a phase a restarted driver resumes from.
pub fn a_restart_at_any_call_resumes_the_move_test() -> Nil {
  let made = clean_calls()
  list.each(numbered(made), fn(n) {
    list.each([StopsBefore, StopsAfter], fn(stop) {
      use source, target, id <- pair
      let log = process.new_subject()
      stopped(source, id, connect(target, log, once(n, stop)))
      drive(source, id, connect(target, log, fn(_, _) { Answered }))
      let move = settled(source, id)
      assert move.state == moves.Checklist
        as { "call " <> int.to_string(n) <> ": " <> string.inspect(move) }
      assert transcript(target) == texts
    })
  })
}

/// A target that dropped a staged import while the source was away (its
/// staging expires after a week) is given the manifest again, and the copy
/// starts over.
pub fn an_import_the_target_dropped_is_staged_again_test() -> Nil {
  use source, target, id <- pair
  let log = process.new_subject()
  stopped(source, id, connect(target, log, once(1, StopsAfter)))
  let assert Ok(move) = moves.read(source.ledger, id)
  assert move.state == moves.Copying
  let assert Ok(Nil) =
    store_fixture.write(target.ledger, "DELETE FROM transfers", [])
  drive(source, id, connect(target, log, fn(_, _) { Answered }))
  assert settled(source, id).state == moves.Checklist
  assert transcript(target) == texts
}

/// A segment the target's verification finds broken is dropped there; the
/// driver goes back to copying, sends it again and activates.
pub fn a_segment_broken_on_the_way_is_sent_again_test() -> Nil {
  use source, target, id <- pair
  let log = process.new_subject()
  let first = "/transfers/" <> id <> "/import/segments/0"
  let altered = process.new_subject()
  let fate = fn(_n, call: Call) {
    case call.path == first, process.receive(altered, 0) {
      True, Error(Nil) -> {
        process.send(altered, Nil)
        // As many bytes, none of them the segment's.
        move_relay.Altered(fn(body) {
          <<0:size({ bit_array.byte_size(body) * 8 })>>
        })
      }
      _, Ok(Nil) -> {
        process.send(altered, Nil)
        Answered
      }
      _, _ -> Answered
    }
  }
  drive(source, id, connect(target, log, fate))
  let move = settled(source, id)
  assert move.state == moves.Checklist
  assert transcript(target) == texts
  // The refused activation, then the one after the copy resumed.
  let activations =
    list.count(move_relay.calls(log), fn(call) {
      string.ends_with(call.path, "/activate")
    })
  assert activations == 2
}

/// A session whose profile the target lacks moves all the same, keeping the
/// profile it names, so a sign-in there or another model lets it go on.
pub fn a_session_the_target_cannot_run_yet_moves_test() -> Nil {
  use source, target, id <- pair
  let log = process.new_subject()
  drive(
    source,
    id,
    move_relay.connector(move_relay.target(target, lacking), log, fn(_, _) {
      Answered
    }),
  )
  let move = settled(source, id)
  assert move.error == None
  assert move.state == moves.Checklist
  assert transcript(target) == texts
  let provider = fn(daemon: Daemon) {
    store_fixture.read(
      daemon.ledger,
      "SELECT provider FROM sessions WHERE id='s'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  }
  assert provider(target) == provider(source)
}

/// A move that switches a session to a profile the target can't run it on
/// fails at activation, naming it, before anything is applied there. So does
/// any session it can't run on a target from before it took them.
pub fn a_session_that_cannot_run_there_fails_the_move_test() -> Nil {
  let fails = fn(profiles, fate) {
    use source, target, id <- pair
    let assert Ok(Nil) =
      store_fixture.write(source.ledger, "UPDATE moves SET profiles=?", [
        sqlight.text(profiles),
      ])
    let log = process.new_subject()
    let reach =
      move_relay.connector(move_relay.target(target, lacking), log, fate)
    drive(source, id, reach)
    let move = settled(source, id)
    assert move.state == moves.Failed
    let assert Some(error) = move.error
    assert error.code == "profile_unavailable"
    assert string.contains(error.detail, "(s)")
    assert string.contains(error.detail, "does not list fixture")
    assert !transfer_pair.has_session(target, "s")
  }
  fails("{\"s\":\"other\"}", fn(_, _) { Answered })
  unnamed_fails()
  // A source from before the target took such sessions does not allow it.
  fails("{}", fn(_, call: Call) {
    case string.ends_with(call.path, "/activate") {
      True -> Altered(without_allowance)
      False -> Answered
    }
  })
  let older =
    json.object([
      #("protocol", json.int(transfer.protocol)),
      #("code", json.string("profile_unavailable")),
      #("detail", json.string("s: this daemon can't run it")),
      #(
        "sessions",
        json.preprocessed_array([
          json.object([
            #("session_id", json.string("s")),
            #("ok", json.bool(False)),
            #("problem", json.string("no_model")),
            #("alternatives", json.array([], json.string)),
          ]),
        ]),
      ),
    ])
    |> json.to_string
    |> bit_array.from_string
  fails("{}", fn(_, call: Call) {
    case string.ends_with(call.path, "/activate") {
      True -> Instead(#(422, older))
      False -> Answered
    }
  })
}

/// An activation's body as an older source sends it.
fn without_allowance(body: BitArray) -> BitArray {
  let assert Ok(request) =
    json.parse_bits(body, wire.transfer_activation_decoder())
  let sessions =
    list.map(request.sessions, fn(session) {
      assert session.allow_unfit == Some(True)
      wire.TransferSessionProfile(..session, allow_unfit: None)
    })
  wire.TransferActivation(..request, sessions:)
  |> wire.encode_transfer_activation
  |> json.to_string
  |> bit_array.from_string
}

/// A session that names no profile would run on whatever is active there. The
/// profile this daemon would use for it says nothing about that, even when
/// the target has one of the same name, so the move is refused.
fn unnamed_fails() -> Nil {
  use source, target, id <- pair
  let assert Ok(Nil) =
    store_fixture.write(source.ledger, "UPDATE sessions SET provider=''", [])
  let assert Ok(Nil) =
    albedo_file.write(source.home <> "/config.json", <<
      "{\"active\":\"same\",\"providers\":{\"same\":{\"extension\":\"openai\",\"protocol\":\"responses\",\"model\":\"fixture\"}}}",
    >>)
  let same = fn(wants: List(#(String, String, String))) {
    list.map(wants, fn(want) {
      let has = want.1 == "same"
      child_models.Fit(want.0, want.1, want.2, has, has, [])
    })
  }
  let log = process.new_subject()
  let to = move_relay.target(target, same)
  drive(source, id, move_relay.connector(to, log, fn(_, _) { Answered }))
  let move = settled(source, id)
  assert move.state == moves.Failed
  let assert Some(error) = move.error
  assert error.code == "profile_unavailable"
  assert string.contains(error.detail, "names no provider profile")
  assert !transfer_pair.has_session(target, "s")
}

/// Fits of a target that has each profile named, without its model.
fn lacking(wants: List(#(String, String, String))) -> List(child_models.Fit) {
  list.map(wants, fn(want) {
    child_models.Fit(want.0, want.1, want.2, True, False, [])
  })
}

/// A target whose answers name another protocol, or none as one from
/// before this protocol does, fails the move saying which side to update.
pub fn a_target_speaking_another_protocol_fails_the_move_test() -> Nil {
  let status = fn(protocol) {
    json.object(
      list.flatten([
        case protocol {
          Some(protocol) -> [#("protocol", json.int(protocol))]
          None -> []
        },
        [
          #("state", json.string("staging")),
          #("bytes", json.int(1)),
          #("received", json.array([0], json.int)),
          #("session_id", json.string("s")),
          #("lost", json.array([], json.string)),
          #("error", json.null()),
        ],
      ]),
    )
    |> json.to_string
    |> bit_array.from_string
  }
  let fails = fn(protocol, side) {
    use source, target, id <- pair
    let log = process.new_subject()
    drive(
      source,
      id,
      connect(target, log, fn(_, _) { Instead(#(200, status(protocol))) }),
    )
    let move = settled(source, id)
    assert move.state == moves.Failed
    let assert Some(error) = move.error
    assert error.code == "transfer_protocol"
    assert string.contains(error.detail, "update albedo on " <> side)
  }
  fails(None, "vassago")
  fails(Some(transfer.protocol - 1), "vassago")
  fails(Some(transfer.protocol + 1), "this machine")
}

/// The relatives the source names in its activation are recorded on the
/// target in the commit that makes the sessions live; one naming a session
/// the import lacks is refused before anything applies.
pub fn activation_records_the_relatives_as_the_sessions_go_live_test() -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  transfer_pair.session(source, "s", "/source", texts)
  let adapters = transfer_pair.adapters(source)
  let id = transfer_pair.staged(source, target, "s", adapters, adapters)
  let to = move_relay.target(target, move_relay.fitting)
  let request = fn(session) {
    transfers.ActivateRequest(
      transfer.protocol,
      [#("s", "fixture", "fixture")],
      [],
      transfers.Family("origin-daemon", "here", [
        transfers.Stub(session, "p", "parent", "boss"),
      ]),
      unfit: [],
    )
  }
  let assert Error(refused) =
    http_transfers.activate_import(to, id, request("x"))
  assert refused.code == "invalid_request"
  assert !transfer_pair.has_session(target, "s")
  let assert Ok(#(200, _)) =
    http_transfers.activate_import(to, id, request("s"))
  let assert Ok(stubs) =
    store_fixture.read(
      target.ledger,
      "SELECT member, relation, name, peer, host FROM family_remote WHERE session='s'",
      [],
      {
        use member <- decode.field(0, decode.string)
        use relation <- decode.field(1, decode.string)
        use name <- decode.field(2, decode.string)
        use peer <- decode.field(3, decode.string)
        use host <- decode.field(4, decode.string)
        decode.success(#(member, relation, name, peer, host))
      },
    )
  assert stubs == [#("p", "parent", "boss", "origin-daemon", "here")]
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

// ---- helpers ----------------------------------------------------------------

/// How many calls a clean move makes.
fn clean_calls() -> Int {
  let log = process.new_subject()
  {
    use source, target, id <- pair
    drive(source, id, connect(target, log, fn(_, _) { Answered }))
  }
  list.length(move_relay.calls(log))
}

/// `fate` for call `n`, every other call answered.
fn once(n: Int, fate: Fate) -> fn(Int, Call) -> Fate {
  fn(at, _call) {
    case at == n {
      True -> fate
      False -> Answered
    }
  }
}

fn connect(
  target: Daemon,
  log: Subject(Call),
  fate: fn(Int, Call) -> Fate,
) -> relays.Connector {
  move_relay.connector(move_relay.target(target, move_relay.fitting), log, fate)
}

fn drive(source: Daemon, id: String, connect: relays.Connector) -> Nil {
  moves.drive_with(
    source.home,
    source.ledger,
    transfer_pair.adapters(source),
    id,
    connect,
  )
}

/// Drives the move in a process of its own until `connect` stops it, as a
/// source daemon stopping ends its driver.
fn stopped(source: Daemon, id: String, connect: relays.Connector) -> Nil {
  let driver = process.spawn_unlinked(fn() { drive(source, id, connect) })
  let monitor = process.monitor(driver)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(30_000)
  Nil
}

fn settled(source: Daemon, id: String) -> moves.Move {
  let assert Ok(move) = moves.read(source.ledger, id)
  move
}

/// A source with session `s` and a move of it recorded to start, and an
/// empty target.
fn pair(run: fn(Daemon, Daemon, String) -> Nil) -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  transfer_pair.session(source, "s", "/source", texts)
  let id = transfer_pair.transfer_id()
  let assert Ok(Nil) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO moves(id,session,target,state,created_at,updated_at) VALUES(?,'s','vassago:/w','checking',1,1)",
      [sqlight.text(id)],
    )
  run(source, target, id)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

/// The user texts of session `s` on `daemon`, in order.
fn transcript(daemon: Daemon) -> List(String) {
  let assert Ok(rows) =
    store_fixture.read(
      daemon.ledger,
      "SELECT payload FROM transcript WHERE session='s' AND row_class='user' ORDER BY seq",
      [],
      decode.field(0, decode.bit_array, decode.success),
    )
  list.map(rows, transfer_pair.user_text)
}

/// 0 to `count` - 1.
fn numbered(count: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, count), fn(_, index) { index })
}
