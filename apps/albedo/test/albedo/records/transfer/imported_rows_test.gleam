//// What an activated import brings stays its own, and what the target held
//// stays as it was (robot-docs/workspaces.md, "Moving a session"). A defect
//// here links a moved transcript row to one of the target's own provider
//// calls (an unshifted `produced_by` or `first_sent_by`), counts the moved
//// calls as usage the target made, renumbers a target session's inbox while
//// positioning the imported letters, or applies rows whose key the target
//// already holds instead of sending the import back to ready.
////
//// The source and target are in-process daemons (`transfer_pair`). The
//// target holds calls, letters and an operation of its own sessions, so
//// imported numbers land above its own; an older source is one whose mail
//// table predates inbox positions.

import albedo/records/attachments/uploads
import albedo/records/storage/inbox
import albedo/records/storage/migrations/usage_hours
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/records/transfer/transfers.{Ready, Refusal}
import albedo/records/turn
import albedo/support/store_fixture
import albedo_file
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/location
import albedo_sdk/store
import albedo_sdk/transcript_codec
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

pub fn attached_files_move_with_their_session_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  let assert Ok(_) =
    albedo_file.write_private(source.home <> "/pastes/other/private", <<42>>)
  attachment_cases(source, target)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn attachment_cases(source: Daemon, target: Daemon) -> Nil {
  use bytes <- albedo_property.run(6, qcheck.byte_aligned_bit_array())
  let session = transfer_pair.transfer_id()
  let files = [uploads.Upload("data.bin", bit_array.base64_encode(bytes, True))]
  let assert Ok(checked) = uploads.check(files, location.Local("/source"))
  let assert Ok(#(text, metadata)) =
    uploads.expand("", checked, source.home, session, "input")
  transfer_pair.session(source, session, "/source", [text])
  let _ = transfer_pair.activated(source, target, session)
  let directory = target.home <> "/pastes/" <> session
  assert uploads.read(target.home, session, "input", metadata, text, 0)
    == Ok(bytes)
  assert !albedo_file.is_file(target.home <> "/pastes/other/private")
  let assert Ok([note]) = inbox.waiting(target.ledger, session, [], False)
  assert !turn.starts_turn([note])
  let assert Ok([message]) = inbox.take(target.ledger, session, [note.id])
  assert string.contains(message.text, directory)
}

type Calls {
  Calls(
    /// The moved session's provider calls, named by index.
    calls: Int,
    /// Each moved transcript row's `produced_by` and `first_sent_by`, as an
    /// index into the calls, reduced modulo their count.
    links: List(#(Option(Int), Option(Int))),
    /// Calls the target's own session made before the import.
    own: Int,
  )
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn imported_calls_keep_their_links_and_are_not_target_usage_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  // The trigger that counts a call into the hourly totals is a migration.
  let assert Ok(Nil) = usage_hours.run(target.ledger)
  calls_cases(source, target)
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn calls_cases(source: Daemon, target: Daemon) -> Nil {
  // Each case imports a whole session, so the gate runs few.
  use case_ <- albedo_property.run(8, calls_case())
  let id = transfer_pair.transfer_id()
  let moved = "calls-" <> id
  transfer_pair.session(source, moved, "/source", [])
  let ids = list.map(int_range(case_.calls), fn(n) { call(source, moved, n) })
  let expected =
    list.map(case_.links, fn(link) {
      let #(produced, sent) = link
      let name = fn(index: Option(Int)) {
        case index, case_.calls {
          Some(n), calls if calls > 0 -> Some(n % calls)
          _, _ -> None
        }
      }
      let #(produced, sent) = #(name(produced), name(sent))
      let assert Ok(_) =
        store_fixture.write(
          source.ledger,
          "INSERT INTO transcript(session,payload,row_class,produced_by,first_sent_by) VALUES(?,?,'user',?,?)",
          [
            sqlight.text(moved),
            sqlight.blob(transcript_codec.pack(types.User("moved row"))),
            sqlight.nullable(sqlight.int, option.map(produced, at(ids, _))),
            sqlight.nullable(sqlight.int, option.map(sent, at(ids, _))),
          ],
        )
      #(option.map(produced, model), option.map(sent, model))
    })
  assert linked(source, moved) == expected
  // The target's own calls take the numbers the source's calls had.
  let own = "own-" <> id
  transfer_pair.session(target, own, "/here", ["own row"])
  list.each(int_range(case_.own), fn(n) { call(target, own, 100 + n) })
  let before = usage(target)

  let transfer = transfer_pair.activated(source, target, moved)
  // Each moved row still names the call that produced or first sent it.
  assert linked(target, moved) == expected
  // The calls arrived, but the target did not make them; activating again
  // counts nothing either.
  assert rows(target, "provider_requests", moved) == case_.calls
  assert usage(target) == before
  let assert Ok(_) =
    transfers.activate(
      target.ledger,
      target.home,
      transfer_pair.adapters(target),
      transfer,
      [],
      transfer_pair.no_family,
      fn(_) { Nil },
    )
  assert usage(target) == before
  // A call the session makes here counts.
  call(target, moved, 200)
  assert usage(target) == before + 1
}

/// Records call `n` of `session`, named `model(n)`, and answers its id.
fn call(daemon: Daemon, session: String, n: Int) -> Int {
  let assert Ok(_) =
    store_fixture.write(
      daemon.ledger,
      "INSERT INTO provider_requests(session,kind,profile,provider,model,started_ms,finished_ms,outcome,head_hash,inputs) VALUES(?,'turn','fixture','fixture',?,1,1,'ok','head',0)",
      [sqlight.text(session), sqlight.text(model(n))],
    )
  let assert Ok([id]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT max(id) FROM provider_requests WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  id
}

fn model(n: Int) -> String {
  "model-" <> int.to_string(n)
}

/// The calls each of `session`'s rows names, among the session's own calls.
fn linked(
  daemon: Daemon,
  session: String,
) -> List(#(Option(String), Option(String))) {
  let assert Ok(found) =
    store_fixture.read(
      daemon.ledger,
      "SELECT p.model, s.model FROM transcript t
       LEFT JOIN provider_requests p ON p.id=t.produced_by AND p.session=t.session
       LEFT JOIN provider_requests s ON s.id=t.first_sent_by AND s.session=t.session
       WHERE t.session=? ORDER BY t.seq",
      [sqlight.text(session)],
      {
        use produced <- decode.field(0, decode.optional(decode.string))
        use sent <- decode.field(1, decode.optional(decode.string))
        decode.success(#(produced, sent))
      },
    )
  found
}

fn usage(daemon: Daemon) -> Int {
  let assert Ok([calls]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT COALESCE(SUM(calls),0) FROM usage_hours",
      [],
      decode.field(0, decode.int, decode.success),
    )
  calls
}

fn calls_case() -> Generator(Calls) {
  let index = qcheck.option_from(qcheck.bounded_int(0, 3))
  use calls <- qcheck.bind(qcheck.bounded_int(0, 3))
  use links <- qcheck.bind(qcheck.generic_list(
    qcheck.tuple2(index, index),
    qcheck.bounded_int(1, 4),
  ))
  use own <- qcheck.map(qcheck.bounded_int(1, 3))
  Calls(calls:, links:, own:)
}

type Letter {
  Letter(created_at: Int, position: Int, deliver: String, delivered: Bool)
}

type Inbox {
  Inbox(
    /// The target session's own letters.
    own: List(Letter),
    /// The moved session's letters.
    moved: List(Letter),
    /// Whether the source predates inbox positions.
    older: Bool,
  )
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn activation_leaves_the_targets_inbox_as_it_was_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let current = transfer_pair.start()
  let older = transfer_pair.start()
  // A daemon from before inbox positions exports mail without them.
  let assert Ok(Nil) =
    store.writing(older.ledger, albedo_sqlite.exec(
      "DROP INDEX mail_waiting; ALTER TABLE mail DROP COLUMN position",
      on: _,
    ))
  let target = transfer_pair.start()
  inbox_cases(current, older, target)
  transfer_pair.stop(current)
  transfer_pair.stop(older)
  transfer_pair.stop(target)
}

fn inbox_cases(current: Daemon, older: Daemon, target: Daemon) -> Nil {
  use case_ <- albedo_property.run(10, inbox_case())
  let source = case case_.older {
    True -> older
    False -> current
  }
  let id = transfer_pair.transfer_id()
  let moved = "letters-" <> id
  transfer_pair.session(source, moved, "/source", ["moved row"])
  list.index_map(case_.moved, fn(letter, n) {
    post(source, moved, "moved-" <> int.to_string(n) <> "-" <> id, letter)
  })
  let own = "inbox-" <> id
  transfer_pair.session(target, own, "/here", ["own row"])
  list.index_map(case_.own, fn(letter, n) {
    post(target, own, "own-" <> int.to_string(n) <> "-" <> id, letter)
  })
  let before = inbox(target)
  let _ = transfer_pair.activated(source, target, moved)
  assert inbox(target) == before
}

/// Posts `letter`, with its position where the daemon's mail has them.
fn post(daemon: Daemon, recipient: String, id: String, letter: Letter) -> Nil {
  let delivered_at = case letter.delivered {
    True -> sqlight.int(letter.created_at + 1)
    False -> sqlight.null()
  }
  let assert Ok([positioned]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT count(*) FROM pragma_table_info('mail') WHERE name='position'",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let #(sql, position) = case positioned {
    1 -> #(
      "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,deliver,delivered_at,position) VALUES(?,?,'test','note',?,?,?,?,?)",
      [sqlight.int(letter.position)],
    )
    _ -> #(
      "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,deliver,delivered_at) VALUES(?,?,'test','note',?,?,?,?)",
      [],
    )
  }
  let assert Ok(_) =
    store_fixture.write(
      daemon.ledger,
      sql,
      list.append(
        [
          sqlight.text(id),
          sqlight.text(recipient),
          sqlight.text(id),
          sqlight.int(letter.created_at),
          sqlight.text(letter.deliver),
          delivered_at,
        ],
        position,
      ),
    )
  Nil
}

/// Every letter of the target's own sessions, from every case so far: its
/// id, queue position and delivery.
fn inbox(daemon: Daemon) -> List(#(String, Int, Int)) {
  let assert Ok(found) =
    store_fixture.read(
      daemon.ledger,
      "SELECT id, position, COALESCE(delivered_at,-1) FROM mail
       WHERE recipient LIKE 'inbox-%' ORDER BY id",
      [],
      {
        use id <- decode.field(0, decode.string)
        use position <- decode.field(1, decode.int)
        use delivered <- decode.field(2, decode.int)
        decode.success(#(id, position, delivered))
      },
    )
  found
}

fn inbox_case() -> Generator(Inbox) {
  let letter = {
    use created_at <- qcheck.bind(qcheck.bounded_int(0, 5))
    use position <- qcheck.bind(qcheck.bounded_int(0, 3))
    use attach <- qcheck.bind(qcheck.bool())
    use delivered <- qcheck.map(qcheck.bool())
    Letter(
      created_at:,
      position:,
      deliver: case attach {
        True -> "attach"
        False -> "steer"
      },
      delivered:,
    )
  }
  use own <- qcheck.bind(qcheck.generic_list(letter, qcheck.bounded_int(1, 4)))
  use moved <- qcheck.bind(qcheck.generic_list(letter, qcheck.bounded_int(0, 3)))
  use older <- qcheck.map(qcheck.bool())
  Inbox(own:, moved:, older:)
}

/// A row whose key the target already holds, here an operation id one of
/// its own sessions used, refuses the import before anything applies: it
/// goes back to ready naming the table, and activates once the key is free.
pub fn a_key_the_target_holds_sends_the_import_back_to_ready_test() -> Nil {
  let source = transfer_pair.start()
  let target = transfer_pair.start()
  let id = transfer_pair.transfer_id()
  let moved = "held-" <> id
  let own = "holder-" <> id
  let taken = "operation-" <> id
  transfer_pair.session(source, moved, "/source", ["moved row"])
  transfer_pair.session(target, own, "/here", ["own row"])
  operation(source, taken, moved)
  operation(target, taken, own)
  let transfer =
    transfer_pair.staged(
      source,
      target,
      moved,
      transfer_pair.adapters(source),
      transfer_pair.adapters(target),
    )
  let assert Ok(_) = activate(target, transfer)
  let status = refused(target, transfer, 2000)
  assert status.state == Ready
  let assert Some(Refusal(code: "transfer_collision", detail:)) = status.error
  assert string.contains(detail, "core/operations")
  assert !transfer_pair.has_session(target, moved)
  assert rows(target, "transcript", moved) == 0
  assert rows(target, "operations", own) == 1

  let assert Ok(_) =
    store_fixture.write(target.ledger, "DELETE FROM operations WHERE id=?", [
      sqlight.text(taken),
    ])
  let assert Ok(_) = activate(target, transfer)
  let status = live(target, transfer, 2000)
  assert status.error == None
  assert transfer_pair.has_session(target, moved)
  assert rows(target, "transcript", moved) == 1
  transfer_pair.stop(source)
  transfer_pair.stop(target)
}

fn operation(daemon: Daemon, id: String, session: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      daemon.ledger,
      "INSERT INTO operations(id,fingerprint,kind,target,status,http_status,response,created_at) VALUES(?,'fingerprint','input',?,'accepted',202,'{}',1)",
      [sqlight.text(id), sqlight.text(session)],
    )
  Nil
}

fn activate(
  target: Daemon,
  id: String,
) -> Result(transfers.Status, transfers.Refusal) {
  transfers.activate(
    target.ledger,
    target.home,
    transfer_pair.adapters(target),
    id,
    [],
    transfer_pair.no_family,
    fn(_) { Nil },
  )
}

/// The import's status once the activation stopped on an error.
fn refused(target: Daemon, id: String, tries: Int) -> transfers.Status {
  let found =
    poll.until(tries * 5, 5, fn() {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      case status.error {
        Some(_) -> Ok(status)
        None -> Error(Nil)
      }
    })
  case found {
    Ok(status) -> status
    Error(Nil) -> panic as "the activation never stopped"
  }
}

fn live(target: Daemon, id: String, tries: Int) -> transfers.Status {
  let found =
    poll.until(tries * 5, 5, fn() {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      case status.state {
        transfers.Active -> Ok(status)
        _ -> Error(Nil)
      }
    })
  case found {
    Ok(status) -> status
    Error(Nil) -> {
      let assert Ok(status) = transfers.status(target.ledger, target.home, id)
      panic as { "the import never went live: " <> string.inspect(status) }
    }
  }
}

fn rows(daemon: Daemon, table: String, session: String) -> Int {
  let column = case table {
    "operations" -> "target"
    _ -> "session"
  }
  let assert Ok([n]) =
    store_fixture.read(
      daemon.ledger,
      "SELECT count(*) FROM " <> table <> " WHERE " <> column <> "=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  n
}

fn at(items: List(Int), index: Int) -> Int {
  let assert [item, ..] = list.drop(items, index)
  item
}

fn int_range(count: Int) -> List(Int) {
  int.range(from: 0, to: count, with: [], run: fn(acc, n) { [n, ..acc] })
  |> list.reverse
}
