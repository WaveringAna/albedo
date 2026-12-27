//// A move waits at its checklist until `finish`, which tells the target what
//// the source took after its export (a late webhook or schedule run), so the
//// target skips it, and only then marks the sessions moved
//// (robot-docs/workspaces.md, "Moving a session"). A finish that cannot
//// reach the target stays at the checklist with the error and a later
//// finish completes it. A defect loses a late delivery, reports one twice,
//// marks the session moved before the target knows, or leaves the move
//// stuck. The target is an in-process daemon with a live import; the
//// connector either reaches it or fails as ssh does.

import albedo/records/transfer/moves
import albedo/records/transfer/relays
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers
import albedo/support/store_fixture
import albedo_ext_discord/gateway/manager as discord_manager
import albedo_ext_discord/generated/sql/ledger_sql as discord_sql
import albedo_ext_discord/transfer as discord_transfer
import albedo_ext_webhooks/generated/sql/ledger_sql as webhook_sql
import albedo_ext_webhooks/transfer as webhook_transfer
import albedo_property
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

pub fn missing_optional_schema_is_skipped_but_an_incomplete_schema_refuses_test() -> Nil {
  let source = transfer_pair.start()
  let adapter = discord_transfer.adapter(discord_manager.new())
  let finish = fn(session, adapter) {
    let id = transfer_pair.transfer_id()
    let assert Ok(Nil) =
      store_fixture.write(
        source.ledger,
        "INSERT INTO moves(id,session,target,state,created_at,updated_at,sessions,since) VALUES(?,?,'vassago:/w','checklist',1,1,?,?)",
        [
          sqlight.text(id),
          sqlight.text(session),
          sqlight.text(json.to_string(json.array([session], json.string))),
          sqlight.int(1),
        ],
      )
    moves.finish_with(source.ledger, [adapter], id, connector(source, False))
  }
  transfer_pair.session(source, "never-installed", "/source", [])
  let assert Ok(move) = finish("never-installed", adapter)
  assert move.state == moves.Active

  transfer_pair.session(source, "broken", "/source", [])
  let assert Ok(Nil) =
    store.writing(source.ledger, discord_sql.initialise_schema)
  let assert Ok(_) = store.writing(source.ledger, discord_sql.add_token_ref)
  let assert Ok(Nil) =
    store.query(source.ledger, fn(db) {
      albedo_sqlite.exec(
        "INSERT INTO discord_bots(id,session,name,token,owner_id) VALUES('bot','broken','bot','token','owner'); DROP TABLE discord_channels",
        on: db,
      )
    })
  let assert Ok(move) = finish("broken", adapter)
  assert move.state == moves.Checklist
  let assert Some(error) = move.error
  assert error.code == "storage"
  assert string.contains(error.detail, "discord_channels")
  assert moves.moved(source.ledger, "broken") == Ok(None)

  transfer_pair.session(source, "broken-occurrences", "/source", [])
  let assert Ok(Nil) =
    store.writing(source.ledger, webhook_sql.initialise_schema)
  let assert Ok(_) = store.writing(source.ledger, webhook_sql.add_hook_columns)
  let assert Ok(_) = store.writing(source.ledger, webhook_sql.add_secret_ref)
  let assert Ok(Nil) =
    store.writing(source.ledger, albedo_sqlite.exec(
      "DROP TABLE webhook_deliveries",
      on: _,
    ))
  let assert Ok(move) = finish("broken-occurrences", webhook_transfer.adapter())
  assert move.state == moves.Checklist
  let assert Some(error) = move.error
  assert error.code == "storage"
  assert string.contains(error.detail, "webhook_deliveries")
  transfer_pair.stop(source)
}

type Op {
  /// A webhook event reaches the session here after its export.
  Deliver
  /// Finish, with the target reachable or not.
  Finish(reachable: Bool)
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn finish_reports_every_late_delivery_once_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  finish_cases(source, target)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn finish_cases(source: Daemon, target: Daemon) -> Nil {
  // Each case imports a whole session, so the gate runs few;
  // test/discovery.sh runs many more.
  use ops <- albedo_property.run(
    8,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 8)),
  )
  let session = "s-" <> transfer_pair.transfer_id()
  transfer_pair.session(source, session, "/source", ["hello"])
  let since = 1000
  let id = transfer_pair.transfer_id()
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO moves(id,session,target,state,created_at,updated_at,sessions,since) VALUES(?,?,'vassago:/w','checklist',1,1,?,?)",
      [
        sqlight.text(id),
        sqlight.text(session),
        sqlight.text(json.to_string(json.array([session], json.string))),
        sqlight.int(since),
      ],
    )
  // The target's import of the session under the same transfer id.
  let imported = transfer_pair.activated(source, target, session)
  let assert Ok(_) =
    store_fixture.write(source.ledger, "UPDATE moves SET id=? WHERE id=?", [
      sqlight.text(imported),
      sqlight.text(id),
    ])
  let id = imported
  // What the source took, whether the move went live, and what it had taken
  // when it did.
  let #(_delivered, active, expected) =
    list.fold(ops, #([], False, []), fn(state, op) {
      let #(delivered, active, expected) = state
      case op {
        Deliver -> {
          let letter = deliver(source, session, since + 1)
          #([letter, ..delivered], active, expected)
        }
        Finish(reachable:) -> {
          let assert Ok(move) =
            moves.finish_with(
              source.ledger,
              transfer_pair.adapters(source),
              id,
              connector(target, reachable),
            )
          // Nothing to report needs no connection.
          let goes = active || reachable || delivered == []
          case goes {
            True -> {
              assert move.state == moves.Active
              assert moves.moved(source.ledger, session) != Ok(None)
            }
            False -> {
              assert move.state == moves.Checklist
              assert option.map(move.error, fn(e) { e.code })
                == option.Some("target_unreachable")
              assert moves.moved(source.ledger, session) == Ok(None)
            }
          }
          let expected = case active, goes {
            False, True -> delivered
            _, _ -> expected
          }
          #(delivered, goes, expected)
        }
      }
    })
  // Exactly the letters taken before the finish that went live are known to
  // the target, each once; a later finish reports nothing again.
  let reported = reported(target, id)
  assert list.length(list.unique(reported)) == list.length(reported)
  assert list.sort(reported, string.compare)
    == list.sort(expected, string.compare)
  let _ = active
  Nil
}

fn deliver(source: Daemon, session: String, at: Int) -> String {
  let letter = "event-" <> transfer_pair.transfer_id()
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at) VALUES(?,?,'webhook','event','{}',?,?)",
      [
        sqlight.text(letter),
        sqlight.text(session),
        sqlight.int(at),
        sqlight.int(at),
      ],
    )
  letter
}

fn reported(target: Daemon, id: String) -> List(String) {
  let assert Ok(keys) =
    store_fixture.read(
      target.ledger,
      "SELECT key FROM transfer_occurrences WHERE transfer=? AND kind=?",
      [sqlight.text(id), sqlight.text(transfer.kind_name(transfer.letter))],
      decode.field(0, decode.string, decode.success),
    )
  keys
}

/// Reaches `target` in process, routing the occurrences call a finish makes,
/// or fails to connect as ssh does when the host is out of reach.
fn connector(target: Daemon, reachable: Bool) -> relays.Connector {
  fn(_ssh_target, host, _ssh_ms, _relay_ms, _waiting) {
    case reachable {
      False ->
        Error(relays.Transport(
          "can't reach " <> host <> ": ssh: Network is unreachable",
        ))
      True ->
        Ok(
          relays.Relay(
            home: target.home,
            send: fn(method, path, _content_type, body, _timeout) {
              route(target, method, path, body)
            },
            close: fn() { Nil },
          ),
        )
    }
  }
}

fn route(
  target: Daemon,
  method: String,
  path: String,
  body: BitArray,
) -> Result(#(Int, BitArray), relays.Trouble) {
  case method, string.split(path, "/") {
    "POST", ["", "transfers", id, "import", "occurrences"] -> {
      let assert Ok(text) = bit_array.to_string(body)
      let assert Ok(occurrences) =
        json.parse(text, {
          use found <- decode.field(
            "occurrences",
            decode.list({
              use kind <- decode.field("kind", decode.string)
              use origin <- decode.field("origin", decode.string)
              use key <- decode.field("key", decode.string)
              decode.success(transfer.Occurrence(
                transfer.parse_kind(kind) |> option_unwrap,
                origin,
                key,
                None,
              ))
            }),
          )
          decode.success(found)
        })
      case
        transfers.record_occurrences(
          target.ledger,
          transfer_pair.adapters(target),
          id,
          occurrences,
        )
      {
        Ok(recorded) ->
          Ok(#(
            200,
            bit_array.from_string(
              json.to_string(json.object([#("recorded", json.int(recorded))])),
            ),
          ))
        Error(refusal) ->
          Ok(#(
            409,
            bit_array.from_string(
              json.to_string(
                json.object([
                  #("code", json.string(refusal.code)),
                  #("detail", json.string(refusal.detail)),
                ]),
              ),
            ),
          ))
      }
    }
    _, _ -> Ok(#(404, bit_array.from_string("{}")))
  }
}

fn option_unwrap(
  found: Result(transfer.TransferKind, Nil),
) -> transfer.TransferKind {
  let assert Ok(kind) = found
  kind
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(#(2, qcheck.return(Deliver)), [
    #(2, qcheck.map(qcheck.bool(), Finish)),
  ])
}
