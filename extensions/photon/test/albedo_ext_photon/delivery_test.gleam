//// Outbound Photon attachment delivery over a scripted helper port.
////
//// Defects: duplicate helper sends when a keyed attachment or reply receipt is
//// already recorded, failing to release a reservation when `UploadAttachment`
//// fails before any message is sent or when Photon definitely refuses the
//// send, releasing a reservation when delivery is uncertain, or allowing both
//// an attachment reply and a text reply to answer the same incoming message.
//// `delivery` coordinates `storage.Storage` with `helper_port.Helper`, so an
//// in-memory SQLite store plus a lightweight stdio helper stub is the cheapest
//// tier that crosses the JSON port framing.

import albedo_ext_photon/delivery
import albedo_ext_photon/ledger.{Pair}
import albedo_ports/subprocess
import albedo_protect
import albedo_sdk/capability
import albedo_sdk/core_tables
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/helper_port
import albedo_sdk/input
import albedo_sdk/session_info.{Standing}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/json
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleeunit/should

pub fn attachment_send_records_receipt_and_reuses_it_without_resending_test() -> Nil {
  let #(ledger_store, db) = open_db()
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let content =
    ledger.AttachmentContent(
      filename: "report.pdf",
      sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      size: 123,
      audio: False,
    )
  let helper =
    scripted_helper([
      #("send_attachment", "{\"ok\": true, \"result\": \"att-msg-1\"}"),
    ])
  use <-
    albedo_protect.finally(run: _, after: fn() { helper_port.close(helper) })

  delivery.send_attachment(
    db,
    pair,
    helper,
    Some("k-att"),
    "/tmp/staged-1",
    "report.pdf",
    False,
    content,
  )
  |> should.equal(Ok("att-msg-1"))

  // Repeating the same key and content returns the stored receipt without
  // invoking the helper again (the scripted helper only has one response).
  delivery.send_attachment(
    db,
    pair,
    helper,
    Some("k-att"),
    "/tmp/staged-2",
    "report.pdf",
    False,
    content,
  )
  |> should.equal(Ok("att-msg-1"))
}

pub fn attachment_upload_failure_and_refusal_release_reservation_test() -> Nil {
  let #(ledger_store, db) = open_db()
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let content =
    ledger.AttachmentContent(
      filename: "voice.m4a",
      sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      size: 512,
      audio: True,
    )
  let helper =
    scripted_helper([
      #(
        "send_attachment",
        "{\"ok\": true, \"result\": {\"upload_failed\": \"timeout\"}}",
      ),
      #(
        "send_attachment",
        "{\"ok\": true, \"result\": {\"refused\": \"invalidArgument\"}}",
      ),
      #("send_attachment", "{\"ok\": true, \"result\": \"att-msg-ok\"}"),
    ])
  use <-
    albedo_protect.finally(run: _, after: fn() { helper_port.close(helper) })

  // Upload failure occurs before SendAttachmentMessage: releases reservation.
  let assert Error(upload_err) =
    delivery.send_attachment(
      db,
      pair,
      helper,
      Some("k-retry"),
      "/tmp/staged",
      "voice.m4a",
      True,
      content,
    )
  assert string.contains(upload_err, "upload failed")

  // Definite refusal also releases reservation.
  let assert Error(refused_err) =
    delivery.send_attachment(
      db,
      pair,
      helper,
      Some("k-retry"),
      "/tmp/staged",
      "voice.m4a",
      True,
      content,
    )
  assert string.contains(refused_err, "refused")

  // Third attempt succeeds under the same key.
  delivery.send_attachment(
    db,
    pair,
    helper,
    Some("k-retry"),
    "/tmp/staged",
    "voice.m4a",
    True,
    content,
  )
  |> should.equal(Ok("att-msg-ok"))
}

pub fn attachment_uncertain_delivery_retains_reservation_test() -> Nil {
  let #(ledger_store, db) = open_db()
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let content =
    ledger.AttachmentContent(
      filename: "photo.jpg",
      sha256: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
      size: 99,
      audio: False,
    )
  let helper =
    scripted_helper([
      #(
        "send_attachment",
        "{\"ok\": false, \"error\": \"Photon delivery is uncertain\"}",
      ),
    ])
  use <-
    albedo_protect.finally(run: _, after: fn() { helper_port.close(helper) })

  let assert Error(err1) =
    delivery.send_attachment(
      db,
      pair,
      helper,
      Some("k-uncertain"),
      "/tmp/staged",
      "photo.jpg",
      False,
      content,
    )
  assert string.contains(err1, "uncertain")

  // Retry must be refused because delivery is uncertain.
  let assert Error(err2) =
    delivery.send_attachment(
      db,
      pair,
      helper,
      Some("k-uncertain"),
      "/tmp/staged",
      "photo.jpg",
      False,
      content,
    )
  assert string.contains(err2, "uncertain")
}

pub fn attachment_reply_shares_reply_reservation_and_releases_on_upload_fail_test() -> Nil {
  let #(ledger_store, db) = open_db()
  use <-
    albedo_protect.finally(run: _, after: fn() { store.close(ledger_store) })
  let pair = Pair("s1", "spectrum:p1", "+15550101111")
  let assert Ok(generation) = ledger.publish_pairing(db, Some(pair))
  let assert Ok(True) =
    ledger.receive_event(
      db,
      noop_inbox(),
      pair,
      generation,
      1,
      Some(ledger.Received(ledger.Text("incoming-1", "send it", []))),
    )
  let content =
    ledger.AttachmentContent(
      filename: "chart.png",
      sha256: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
      size: 400,
      audio: False,
    )
  let helper =
    scripted_helper([
      #(
        "reply_attachment",
        "{\"ok\": true, \"result\": {\"upload_failed\": \"transportError\"}}",
      ),
      #("reply_attachment", "{\"ok\": true, \"result\": \"reply-att-1\"}"),
    ])
  use <-
    albedo_protect.finally(run: _, after: fn() { helper_port.close(helper) })

  // Upload failure releases the reply slot.
  let assert Error(upload_err) =
    delivery.reply_attachment(
      db,
      pair,
      helper,
      "incoming-1",
      "/tmp/staged",
      "chart.png",
      True,
      False,
      content,
    )
  assert string.contains(upload_err, "upload failed")

  // Retry succeeds and records the receipt.
  delivery.reply_attachment(
    db,
    pair,
    helper,
    "incoming-1",
    "/tmp/staged",
    "chart.png",
    True,
    False,
    content,
  )
  |> should.equal(Ok("reply-att-1"))

  // Repeating identical reply returns stored receipt; text reply is refused.
  delivery.reply_attachment(
    db,
    pair,
    helper,
    "incoming-1",
    "/tmp/staged",
    "chart.png",
    True,
    False,
    content,
  )
  |> should.equal(Ok("reply-att-1"))
  let assert Error(_) =
    delivery.reply(db, pair, helper, "incoming-1", "text too", False)
  Nil
}

fn open_db() -> #(store.Store, storage.Storage) {
  let assert Ok(ledger_store) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(albedo_sqlite.exec(
          "PRAGMA foreign_keys=ON;CREATE TABLE sessions(id TEXT PRIMARY KEY, stage TEXT NOT NULL DEFAULT 'idle', moved TEXT);INSERT INTO sessions(id, stage, moved) VALUES('s1', 'idle', NULL);",
          on: conn,
        ))
        use _ <- result.try(extension_sql.create_session_extensions(db: conn))
        use _ <- result.try(grants.publish_in(conn, []))
        albedo_sqlite.run(
          "INSERT INTO session_extensions(session, name, enabled) VALUES('s1', 'photon', 1)",
          on: conn,
          with: [],
        )
      },
      fixture_tables(),
    )
  let db =
    storage.new(ledger_store, "photon", ledger.tables)
    |> storage.declare([
      capability.Selection,
      capability.Inbox,
      capability.Correspondence,
    ])
  let assert Ok(Nil) = ledger.initialise(db, noop_inbox())
  #(ledger_store, db)
}

fn unused_one(_: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_: a, _: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_: a, _: b, _: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_: a, _: b, _: c, _: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_: a, _: b, _: c, _: d, _: e) -> Result(value, String) {
  Error("unused")
}

fn empty_rows(_: a, _: b) -> Result(List(row), String) {
  Ok([])
}

fn fixture_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: fn(_, _) { Ok(Some(Standing(importing: False, moved: False))) },
      importing: unused_two,
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: core_tables.Mail(
      statuses: empty_rows,
      queued: empty_rows,
      filed: fn(_, _, _, _, _) { Ok([]) },
      unfiled_recipients: empty_rows,
      file: fn(_, _, _) { Ok(Nil) },
      requested: empty_rows,
      open_counts: unused_two,
    ),
    images: core_tables.Images(payload: unused_two, insert: fn(_, _) { Ok(Nil) }),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: unused_four),
  )
}

fn noop_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(True) },
    post_in: fn(_, _) { Ok(True) },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn scripted_helper(responses: List(#(String, String))) -> helper_port.Helper {
  let assert Ok(python) = subprocess.on_path("python3")
  let encoded =
    json.array(responses, fn(entry) {
      json.array([entry.0, entry.1], json.string)
    })
    |> json.to_string
  let script =
    "import json, sys\n"
    <> "queue = json.loads("
    <> json.to_string(json.string(encoded))
    <> ")\n"
    <> "for raw in sys.stdin:\n"
    <> "    msg = json.loads(raw)\n"
    <> "    if not queue:\n"
    <> "        sys.stdout.write(json.dumps({'type': 'reply', 'id': msg['id'], 'ok': False, 'error': 'unexpected extra call'}) + '\\n')\n"
    <> "        sys.stdout.flush()\n"
    <> "        continue\n"
    <> "    expected_op, body = queue.pop(0)\n"
    <> "    assert msg['op'] == expected_op, (msg['op'], expected_op)\n"
    <> "    reply = json.loads(body)\n"
    <> "    reply['type'] = 'reply'\n"
    <> "    reply['id'] = msg['id']\n"
    <> "    sys.stdout.write(json.dumps(reply) + '\\n')\n"
    <> "    sys.stdout.flush()\n"
  let assert Ok(helper) =
    helper_port.open_command(python, ["-u", "-c", script], 65_536, fn(_) { Nil })
  helper
}
