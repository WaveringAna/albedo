//// Before a move, preflight asks the target whether it would take the
//// session (robot-docs/workspaces.md, "Moving a session"): its daemon
//// reachable, and in one `POST /transfers/check` its transfer protocol this
//// daemon's, its schema taking every column the export sends, and the
//// session able to run there. It writes nothing on either side. A defect
//// offers a move the target will refuse at staging, refuses one it would
//// take, or leaves a receipt behind. The target is an in-process daemon
//// whose check route runs on its real store; the profile answer is
//// scripted, since it reads the target's own provider configuration.

import albedo/records/transfer/move_relay
import albedo/records/transfer/moves
import albedo/records/transfer/relays
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/support/store_fixture
import albedo_file
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_compatible_target_is_offered_and_nothing_is_written_test() -> Nil {
  use source, target, session <- pair
  // An import the target staged long ago, which its staging would expire:
  // preflight must leave it.
  let assert Ok(_) =
    store_fixture.write(
      target.ledger,
      "INSERT INTO transfers(id,role,intent,state,manifest,bytes,created_at,updated_at,workspace) VALUES('0195f3a2-0000-7000-8000-00000000beef','import','old','staging','{}',21,0,0,'/old')",
      [],
    )
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "vassago:/w",
      reaching(target),
    )
  assert found.available
  assert found.code == None
  assert found.protocol == Some(transfer.protocol)
  assert found.home == Some(target.home)
  assert written(source) == 0
  assert written(target) == 1
}

/// A newer source sends a column the target's table lacks: the target is
/// older, which preflight says before any byte moves.
pub fn a_column_the_target_lacks_refuses_the_move_test() -> Nil {
  use source, target, session <- pair
  let assert Ok(_) =
    store.query(source.ledger, albedo_sqlite.exec(
      "ALTER TABLE sessions ADD COLUMN check_probe TEXT",
      on: _,
    ))
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "vassago:/w",
      reaching(target),
    )
  assert !found.available
  assert found.code == Some("transfer_target_older")
  let assert Some(reason) = found.reason
  assert string.contains(reason, "core/sessions here lacks check_probe")
  assert written(source) == 0
  assert written(target) == 0
}

/// A target of another protocol refuses the check naming its own; one from
/// before this protocol names none, or has no check route at all.
pub fn another_protocol_is_refused_naming_the_side_to_update_test() -> Nil {
  use source, _target, session <- pair
  let ask = fn(answer) {
    let assert Ok(found) =
      moves.preflight_with(
        source.ledger,
        source.home,
        transfer_pair.adapters(source),
        session,
        "vassago:/w",
        answering(answer),
      )
    found
  }
  let refusal = fn(fields) {
    json.object([
      #("code", json.string("transfer_protocol")),
      #("detail", json.string("the source speaks another protocol")),
      ..fields
    ])
  }
  let older = [
    reply(422, refusal([])),
    reply(422, refusal([#("protocol", json.int(transfer.protocol - 1))])),
    reply(404, json.object([])),
  ]
  list.each(older, fn(answer) {
    let found = ask(answer)
    assert !found.available
    assert found.code == Some("transfer_protocol")
    let assert Some(reason) = found.reason
    assert string.contains(reason, "update albedo on vassago")
  })
  let newer =
    ask(reply(422, refusal([#("protocol", json.int(transfer.protocol + 1))])))
  assert newer.code == Some("transfer_protocol")
  let assert Some(reason) = newer.reason
  assert string.contains(reason, "update albedo on this machine")
}

/// A target that can't run the session yet takes it, and preflight says what
/// it lacks. One from before it took such sessions would refuse the move
/// after the copy, so preflight refuses it first, saying what to do.
pub fn a_session_the_target_cannot_run_yet_is_offered_if_it_takes_it_test() -> Nil {
  use source, _target, session <- pair
  let ask = fn(fields) {
    let assert Ok(found) =
      moves.preflight_with(
        source.ledger,
        source.home,
        transfer_pair.adapters(source),
        session,
        "vassago:/w",
        answering(reply(
          200,
          json.object([
            #("protocol", json.int(transfer.protocol)),
            #(
              "sessions",
              json.preprocessed_array([
                json.object([
                  #("session_id", json.string(session)),
                  #("ok", json.bool(False)),
                  #("problem", json.string("no_profile")),
                  #("alternatives", json.array([], json.string)),
                ]),
              ]),
            ),
            ..fields
          ]),
        )),
      )
    let assert [run] = found.runs_there
    assert !run.ok
    let assert Some(_) = run.reason
    found
  }
  let taken = ask([#("takes_unfit", json.bool(True))])
  assert taken.available
  assert taken.reason == None
  assert taken.code == None
  // One that names no profile would run there on whatever is active.
  let assert Ok(Nil) =
    store_fixture.write(source.ledger, "UPDATE sessions SET provider=''", [])
  let unnamed = ask([#("takes_unfit", json.bool(True))])
  assert !unnamed.available
  assert unnamed.code == Some("profile_unavailable")
  let assert Some(reason) = unnamed.reason
  assert string.contains(reason, "choose its model with /model first")
  let assert Ok(Nil) =
    store_fixture.write(
      source.ledger,
      "UPDATE sessions SET provider='fixture'",
      [],
    )
  let older = ask([])
  assert !older.available
  assert older.code == Some("profile_unavailable")
  let assert Some(reason) = older.reason
  assert string.contains(reason, "update albedo on vassago")
}

/// A target out of reach is unavailable with ssh's own words, and no
/// protocol, rather than an error.
pub fn an_unreachable_target_is_unavailable_with_its_reason_test() -> Nil {
  use source, _target, session <- pair
  let assert Ok(found) =
    moves.preflight_with(
      source.ledger,
      source.home,
      transfer_pair.adapters(source),
      session,
      "gone:/srv/project",
      fn(_, _, _, _, _) {
        Error(relays.Transport(
          "can't reach gone: ssh: connect to host gone port 22: Connection refused",
        ))
      },
    )
  assert !found.available
  assert found.host == "gone"
  assert found.protocol == None
  let assert Some(reason) = found.reason
  assert string.contains(reason, "Connection refused")
}

pub fn a_move_pins_the_machine_for_resumption_and_mail_test() -> Nil {
  use source, _, session <- pair
  let home = source.home
  let marker = home <> "/iroh/peers/peer/id"
  let id = string.repeat("a1", 32)
  let target = "iroh://" <> id <> "/w"
  assert relays.destination(home, "peer:/w") == Ok("peer:/w")
  let assert Error(_) = relays.destination(home, "iroh://peer/w")
  let assert Ok(_) = albedo_file.write_private(marker, <<id:utf8, "\n">>)
  let assert Ok(offer) =
    moves.preflight_with(
      source.ledger,
      home,
      transfer_pair.adapters(source),
      session,
      "peer:/w",
      fn(endpoint, host, _, _, _) {
        assert endpoint == "iroh://" <> id
        assert host == "peer"
        Error(relays.Transport("offline"))
      },
    )
  assert !offer.available
  assert relays.destination(home, "peer:/a/../w") == Ok(target)
  assert relays.destination(home, "iroh://peer/w") == Ok(target)
  assert relays.label(home, id) == "peer"
  assert relays.label(home, string.repeat("b2", 32)) == string.repeat("b2", 32)
  assert relays.label(home, "vassago") == "vassago"
  let assert Error(_) = relays.destination(home, "user@peer:/w")
  let assert Ok(_) = albedo_file.write_private(marker, <<"corrupt">>)
  let assert Error(_) = relays.destination(home, "peer:/w")
  let assert Ok(#(endpoint, _)) = relays.remote(target)
  assert endpoint == "iroh://" <> id
}

fn pair(run: fn(Daemon, Daemon, String) -> Nil) -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  transfer_pair.session(source, "s", "/source", ["hello"])
  run(source, target, "s")
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

/// Transfer receipts and moves a daemon holds.
fn written(daemon: Daemon) -> Int {
  let assert Ok([n]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT (SELECT count(*) FROM transfers)+(SELECT count(*) FROM moves)",
      [],
      decode.field(0, decode.int, decode.success),
    )
  n
}

/// A relay to `target`'s own check route; every session fits there.
fn reaching(target: Daemon) -> relays.Connector {
  let to = move_relay.target(target, move_relay.fitting)
  fn(_, _, _, _, _) {
    Ok(
      relays.Relay(
        home: target.home,
        send: fn(method, path, _content_type, body, _timeout) {
          Ok(move_relay.serve(to, method, path, body))
        },
        close: fn() { Nil },
      ),
    )
  }
}

/// A relay to a daemon that answers every call with `answer`.
fn answering(answer: #(Int, BitArray)) -> relays.Connector {
  fn(_, _, _, _, _) {
    Ok(
      relays.Relay(
        home: "/elsewhere",
        send: fn(_, _, _, _, _) { Ok(answer) },
        close: fn() { Nil },
      ),
    )
  }
}

fn reply(status: Int, body: json.Json) -> #(Int, BitArray) {
  #(status, bit_array.from_string(json.to_string(body)))
}
