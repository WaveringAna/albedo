//// The Photon outbound send ledger against a model over generated histories of
//// keyed sends, unkeyed sends, receipts, refusals, offline checks, and session
//// cleanup across two pairings.
////
//// Defects: a keyed send authorized twice while pending or already sent, a
//// different text accepted under an existing key, a definite refusal failing
//// to release a pending reservation, a refusal deleting an already-sent row,
//// an offline check missing a stored receipt or returning another key's, an
//// unkeyed send colliding with a keyed send or reusing a client id, cleanup
//// touching another session, or an inactive/moved session reserving a send.
//// The ledger is a store owner, so an in-memory store is the cheapest tier.

import albedo/generated/sql/assembly/composition/selection_sql
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_photon/ledger.{type Pair, Pair}
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import gleeunit/should
import qcheck.{type Generator}
import sqlight

type KeyName {
  Slot(Int)
  /// Looks like an internal auto-generated send key to prove prefixes stay apart.
  AutoPrefixed(Int)
}

type Op {
  ReserveKeyed(pair: Int, key: KeyName, text: Int)
  ReserveUnkeyed(pair: Int, text: Int)
  RecordSent(pair: Int, key: KeyName, receipt: Int)
  ReleaseRefused(pair: Int, key: KeyName)
  OfflineCheck(pair: Int, key: KeyName, text: Int)
  Forget(pair: Int)
}

type Entry {
  Pending(send_key: String, content: ledger.Content)
  Sent(send_key: String, content: ledger.Content, receipt: String)
}

type Model {
  Model(
    entries: Dict(#(Int, String), Entry),
    seen_send_keys: Set(String),
    seen_client_ids: Set(String),
  )
}

fn pair_for(index: Int) -> Pair {
  case index {
    0 -> Pair("s1", "spectrum:p1", "+15550101111")
    _ -> Pair("s2", "spectrum:p2", "+15550102222")
  }
}

fn key_text(name: KeyName) -> String {
  case name {
    Slot(n) -> "k" <> int.to_string(n)
    AutoPrefixed(n) -> "auto:" <> int.to_string(n)
  }
}

fn body_content(n: Int) -> ledger.Content {
  case n {
    0 -> ledger.TextContent("alert-0")
    1 -> ledger.TextContent("alert-1")
    2 ->
      ledger.AttachmentContent(
        filename: "report.pdf",
        sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        size: 1024,
        audio: False,
      )
    _ ->
      ledger.AttachmentContent(
        filename: "voice.m4a",
        sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        size: 2048,
        audio: True,
      )
  }
}

fn receipt_text(n: Int) -> String {
  "spc-sent-" <> int.to_string(n)
}

fn pair_gen() -> Generator(Int) {
  qcheck.from_weighted_generators(#(3, qcheck.return(0)), [
    #(1, qcheck.return(1)),
  ])
}

fn key_gen() -> Generator(KeyName) {
  qcheck.from_weighted_generators(
    #(4, qcheck.map(qcheck.bounded_int(0, 3), Slot)),
    [#(1, qcheck.map(qcheck.bounded_int(0, 1), AutoPrefixed))],
  )
}

fn op_gen() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map3(pair_gen(), key_gen(), qcheck.bounded_int(0, 3), ReserveKeyed),
    ),
    [
      #(3, qcheck.map2(pair_gen(), qcheck.bounded_int(0, 3), ReserveUnkeyed)),
      #(
        4,
        qcheck.map3(pair_gen(), key_gen(), qcheck.bounded_int(0, 9), RecordSent),
      ),
      #(3, qcheck.map2(pair_gen(), key_gen(), ReleaseRefused)),
      #(
        4,
        qcheck.map3(
          pair_gen(),
          key_gen(),
          qcheck.bounded_int(0, 3),
          OfflineCheck,
        ),
      ),
      #(1, qcheck.map(pair_gen(), Forget)),
    ],
  )
}

fn open_store() -> #(store.Store, storage.Storage) {
  let assert Ok(ledger_store) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON;CREATE TABLE sessions(id TEXT PRIMARY KEY, stage TEXT NOT NULL DEFAULT 'idle', moved TEXT);INSERT INTO sessions(id, stage, moved) VALUES('s1', 'idle', NULL), ('s2', 'idle', NULL),('disabled', 'idle', NULL), ('revoked', 'idle', NULL),('moved', 'idle', 'other-daemon'), ('importing', 'importing', NULL);",
      core_store.tables(),
    )
  let assert Ok(Nil) =
    store.writing(ledger_store, fn(conn) {
      use _ <- result.try(extension_sql.create_session_extensions(db: conn))
      use _ <- result.try(selection_sql.set_extension_enabled(
        db: conn,
        session: "s1",
        name: "photon",
        enabled: 1,
      ))
      use _ <- result.try(selection_sql.set_extension_enabled(
        db: conn,
        session: "s2",
        name: "photon",
        enabled: 1,
      ))
      // Photon is on for the moved and importing sessions too, so only their
      // standing refuses them.
      use _ <- result.try(selection_sql.set_extension_enabled(
        db: conn,
        session: "moved",
        name: "photon",
        enabled: 1,
      ))
      use _ <- result.try(selection_sql.set_extension_enabled(
        db: conn,
        session: "importing",
        name: "photon",
        enabled: 1,
      ))
      selection_sql.set_extension_enabled(
        db: conn,
        session: "revoked",
        name: "photon",
        enabled: 0,
      )
    })
  let db = storage.new(ledger_store, "photon", ledger.tables)
  let assert Ok(Nil) = ledger.initialise(db, inbox.extension_inbox())
  #(ledger_store, db)
}

pub fn outbound_send_ledger_matches_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(
    60,
    qcheck.generic_list(op_gen(), qcheck.bounded_int(1, 50)),
  )
  let #(ledger_store, db) = open_store()
  let _ =
    list.fold(ops, Model(dict.new(), set.new(), set.new()), fn(model, op) {
      step(ledger_store, db, model, op)
    })
  assert store.close(ledger_store) == Ok(Nil)
}

fn step(
  ledger_store: store.Store,
  db: storage.Storage,
  model: Model,
  op: Op,
) -> Model {
  case op {
    ReserveKeyed(pair_id, key_name, text_id) ->
      reserve_keyed_step(db, model, pair_id, key_name, text_id)
    ReserveUnkeyed(pair_id, text_id) ->
      reserve_unkeyed_step(db, model, pair_id, text_id)
    RecordSent(pair_id, key_name, receipt_id) ->
      record_sent_step(db, model, pair_id, key_name, receipt_id)
    ReleaseRefused(pair_id, key_name) -> {
      let pair = pair_for(pair_id)
      let key = key_text(key_name)
      case dict.get(model.entries, #(pair_id, key)) {
        Ok(Pending(send_key, _)) -> {
          ledger.release_refused_send(db, pair, send_key)
          |> should.equal(Ok(Nil))
          Model(..model, entries: dict.delete(model.entries, #(pair_id, key)))
        }
        Ok(Sent(send_key, _, _)) -> {
          // A refusal cleanup must never erase a committed receipt.
          ledger.release_refused_send(db, pair, send_key)
          |> should.equal(Ok(Nil))
          model
        }
        Error(Nil) -> model
      }
    }
    OfflineCheck(pair_id, key_name, text_id) ->
      offline_check_step(db, model, pair_id, key_name, text_id)
    // Deleting the session row is all the host does for photon: every photon
    // table cascades from it, so no row may survive into the re-created one.
    Forget(pair_id) -> {
      let session = sqlight.text(pair_for(pair_id).session)
      let assert Ok(Nil) =
        store_fixture.write(ledger_store, "DELETE FROM sessions WHERE id = ?1", [
          session,
        ])
      let assert Ok(Nil) =
        store_fixture.write(
          ledger_store,
          "INSERT INTO sessions(id, stage, moved) VALUES(?1, 'idle', NULL)",
          [session],
        )
      let kept =
        dict.filter(model.entries, fn(entry_key, _) { entry_key.0 != pair_id })
      Model(..model, entries: kept)
    }
  }
}

fn reserve_keyed_step(
  db: storage.Storage,
  model: Model,
  pair_id: Int,
  key_name: KeyName,
  text_id: Int,
) -> Model {
  let pair = pair_for(pair_id)
  let key = key_text(key_name)
  let content = body_content(text_id)
  let actual = ledger.reserve_send(db, pair, Some(key), content)
  case dict.get(model.entries, #(pair_id, key)) {
    Error(Nil) -> {
      let assert Ok(ledger.SendMessage(send_key, client_id)) = actual
      assert !set.contains(model.seen_client_ids, client_id)
      Model(
        entries: dict.insert(
          model.entries,
          #(pair_id, key),
          Pending(send_key, content),
        ),
        seen_send_keys: set.insert(model.seen_send_keys, send_key),
        seen_client_ids: set.insert(model.seen_client_ids, client_id),
      )
    }
    Ok(Pending(_, prior)) if prior == content -> {
      let assert Error(_) = actual
      model
    }
    Ok(Pending(_, _)) -> {
      let assert Error(_) = actual
      model
    }
    Ok(Sent(_, prior, receipt)) if prior == content -> {
      let assert Ok(ledger.SendAlreadySent(got)) = actual
      got |> should.equal(receipt)
      model
    }
    Ok(Sent(_, _, _)) -> {
      let assert Error(_) = actual
      model
    }
  }
}

fn reserve_unkeyed_step(
  db: storage.Storage,
  model: Model,
  pair_id: Int,
  text_id: Int,
) -> Model {
  let pair = pair_for(pair_id)
  let content = body_content(text_id)
  let assert Ok(ledger.SendMessage(send_key, client_id)) =
    ledger.reserve_send(db, pair, None, content)
  assert !set.contains(model.seen_send_keys, send_key)
  assert !set.contains(model.seen_client_ids, client_id)
  Model(
    ..model,
    seen_send_keys: set.insert(model.seen_send_keys, send_key),
    seen_client_ids: set.insert(model.seen_client_ids, client_id),
  )
}

fn record_sent_step(
  db: storage.Storage,
  model: Model,
  pair_id: Int,
  key_name: KeyName,
  receipt_id: Int,
) -> Model {
  let pair = pair_for(pair_id)
  let key = key_text(key_name)
  case dict.get(model.entries, #(pair_id, key)) {
    Ok(Pending(send_key, content)) -> {
      let receipt = receipt_text(receipt_id)
      ledger.record_send_sent(db, pair, send_key, receipt)
      |> should.equal(Ok(receipt))
      Model(
        ..model,
        entries: dict.insert(
          model.entries,
          #(pair_id, key),
          Sent(send_key, content, receipt),
        ),
      )
    }
    _ -> model
  }
}

fn offline_check_step(
  db: storage.Storage,
  model: Model,
  pair_id: Int,
  key_name: KeyName,
  text_id: Int,
) -> Model {
  let pair = pair_for(pair_id)
  let key = key_text(key_name)
  let content = body_content(text_id)
  let actual =
    ledger.offline_send_receipt(db, pair, key, content, "disconnected")
  case dict.get(model.entries, #(pair_id, key)) {
    Error(Nil) -> actual |> should.equal(Error("disconnected"))
    Ok(Sent(_, prior, receipt)) if prior == content ->
      actual |> should.equal(Ok(receipt))
    Ok(_) -> {
      let assert Error(reason) = actual
      assert reason != "disconnected"
    }
  }
  model
}

/// Repeating `photon.reply` with different text on one incoming message must
/// tell the caller to use `photon.send(text)` instead of leaving it stuck.
pub fn duplicate_reply_refusal_names_photon_send_test() -> Nil {
  let #(ledger_store, db) = open_store()
  let pair = pair_for(0)
  let assert Ok(True) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      paired(db, pair),
      1,
      Some(ledger.Received(ledger.Text("incoming-1", "hello", []))),
    )
  let assert Ok(ledger.Send) =
    ledger.reserve_reply(
      db,
      pair,
      "incoming-1",
      ledger.TextContent("first answer"),
    )
  let assert Ok("sent-1") = ledger.record_sent(db, pair, "incoming-1", "sent-1")
  let assert Error(reason) =
    ledger.reserve_reply(
      db,
      pair,
      "incoming-1",
      ledger.TextContent("second answer"),
    )
  assert string.contains(reason, "photon.send")
  assert store.close(ledger_store) == Ok(Nil)
}

/// Text and attachment content must never collide even when the text body
/// spells the exact JSON fingerprint of an attachment, across both sends and
/// replies.
pub fn text_and_attachment_kinds_stay_distinct_test() -> Nil {
  let #(ledger_store, db) = open_store()
  let pair = pair_for(0)
  let attachment =
    ledger.AttachmentContent(
      filename: "report.pdf",
      sha256: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      size: 42,
      audio: False,
    )
  let forged_json =
    "{\"filename\":\"report.pdf\",\"sha256\":\"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\",\"size\":42,\"audio\":false}"

  // Keyed send: attachment reserved then retried identically returns receipt,
  // while text with the exact JSON fingerprint or a changed audio flag fails.
  let assert Ok(ledger.SendMessage(send_key, _)) =
    ledger.reserve_send(db, pair, Some("att-key"), attachment)
  let assert Ok("sent-att") =
    ledger.record_send_sent(db, pair, send_key, "sent-att")
  ledger.reserve_send(db, pair, Some("att-key"), attachment)
  |> should.equal(Ok(ledger.SendAlreadySent("sent-att")))
  ledger.offline_send_receipt(db, pair, "att-key", attachment, "offline")
  |> should.equal(Ok("sent-att"))
  let assert Error(_) =
    ledger.reserve_send(
      db,
      pair,
      Some("att-key"),
      ledger.TextContent(forged_json),
    )
  let assert Error(_) =
    ledger.reserve_send(
      db,
      pair,
      Some("att-key"),
      ledger.AttachmentContent(..attachment, audio: True),
    )

  // Reply slot shared between text and attachments.
  let assert Ok(True) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      paired(db, pair),
      1,
      Some(ledger.Received(ledger.Text("incoming-att", "send file", []))),
    )
  let assert Ok(ledger.Send) =
    ledger.reserve_reply(db, pair, "incoming-att", attachment)
  let assert Ok("reply-att-guid") =
    ledger.record_sent(db, pair, "incoming-att", "reply-att-guid")
  ledger.reserve_reply(db, pair, "incoming-att", attachment)
  |> should.equal(Ok(ledger.AlreadySent("reply-att-guid")))
  ledger.offline_receipt(db, pair, "incoming-att", attachment, "offline")
  |> should.equal(Ok("reply-att-guid"))
  let assert Error(reason) =
    ledger.reserve_reply(
      db,
      pair,
      "incoming-att",
      ledger.TextContent(forged_json),
    )
  assert string.contains(reason, "photon.send_file")
  assert store.close(ledger_store) == Ok(Nil)
}

/// Regression: the note that an image did not decode followed the text, so
/// the cut that bounds a long text to the inbox's body limit removed it, and
/// the session never learned an image was lost. The note now comes first.
pub fn a_long_text_keeps_its_undecodable_image_note_test() -> Nil {
  let #(ledger_store, db) = open_store()
  let pair = pair_for(0)
  let long = string.repeat("😀", input.max_body_bytes / 2)
  let assert Ok(True) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      paired(db, pair),
      1,
      Some(ledger.Received(ledger.Text("incoming-1", long, ["not base64!"]))),
    )
  let assert Ok([#(body, display)]) =
    storage.snapshot(db, fn(connection) {
      albedo_sqlite.rows(
        "SELECT body, display FROM mail WHERE recipient=?",
        on: connection,
        with: [sqlight.text(pair.session)],
        expecting: {
          use body <- decode.field(0, decode.string)
          use display <- decode.field(1, decode.string)
          decode.success(#(body, display))
        },
      )
    })
  assert string.code_unit_size(body) <= input.max_body_bytes
  assert string.contains(body, ledger.undecodable)
  assert string.code_unit_size(display) <= input.max_body_bytes
  assert string.starts_with(display, ledger.undecodable)
  assert store.close(ledger_store) == Ok(Nil)
}

/// Regression: the GUID went into the body's prefix unbounded, so a 1 MiB
/// GUID filled the body limit and the cut removed the note that an image did
/// not decode. A GUID over `max_guid_bytes` now posts a bounded note in the
/// text's place, under a key no reply can address, and replaying the event
/// posts nothing more.
pub fn an_oversized_guid_posts_a_bounded_note_test() -> Nil {
  let #(ledger_store, db) = open_store()
  let pair = pair_for(0)
  let guid = string.repeat("g", input.max_body_bytes)
  let event = Some(ledger.Received(ledger.Text(guid, "hello", ["not base64!"])))
  let generation = paired(db, pair)
  let assert Ok(True) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      generation,
      1,
      event,
    )
  let assert Ok(True) =
    ledger.receive_event(
      db,
      inbox.extension_inbox(),
      pair,
      generation,
      1,
      event,
    )
  let assert Ok([#(id, body)]) =
    storage.snapshot(db, fn(connection) {
      albedo_sqlite.rows(
        "SELECT id, body FROM mail WHERE recipient=?",
        on: connection,
        with: [sqlight.text(pair.session)],
        expecting: {
          use id <- decode.field(0, decode.string)
          use body <- decode.field(1, decode.string)
          decode.success(#(id, body))
        },
      )
    })
  assert string.code_unit_size(body) < ledger.max_guid_bytes
  assert ledger.letter_guid(pair, id) == None
  assert ledger.cursor(db, pair) == Ok(Some(1))
  assert store.close(ledger_store) == Ok(Nil)
}

/// Moved, importing, disabled, revoked, and missing sessions cannot reserve
/// outbound sends.
pub fn inactive_sessions_cannot_reserve_outbound_sends_test() -> Nil {
  let #(ledger_store, db) = open_store()
  list.each(
    ["moved", "importing", "disabled", "revoked", "missing"],
    fn(session_id) {
      let pair = Pair(session_id, "spectrum:p1", "+15550101111")
      let assert Error(_) =
        ledger.reserve_send(
          db,
          pair,
          Some("alert-1"),
          ledger.TextContent("hello"),
        )
      let assert Error(_) =
        ledger.reserve_send(db, pair, None, ledger.TextContent("hello"))
    },
  )
  assert store.close(ledger_store) == Ok(Nil)
}

/// The generation that publishes `pair`, publishing it when it is not.
fn paired(db: storage.Storage, pair: ledger.Pair) -> Int {
  let assert Ok(generation) = ledger.publish_pairing(db, Some(pair))
  generation
}
