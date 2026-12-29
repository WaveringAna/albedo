//// Two peers and a local session share a bare id. Each reply must discharge
//// only its own debt, even when another request crosses it in the outbox.

import albedo/records/storage/mail
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/store_fixture
import albedo_sdk/mail as sdk_mail
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/option.{Some}
import gleam/string
import sqlight

pub fn qualified_requests_are_independent_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  session_fixture.initialise(host)
  session_fixture.create(host, "local", "/tmp")
  session_fixture.create(host, "twin", "/tmp")
  let db = runtime.ledger(host)
  let first = string.repeat("a", 64)
  let second = string.repeat("b", 64)
  let alice = first <> "~twin"
  let bob = second <> "~twin"
  let a = sqlight.text(alice)
  let b = sqlight.text(bob)
  let one = sqlight.text("iroh://" <> first <> "/")
  let two = sqlight.text("iroh://" <> second <> "/")
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO mail(id,recipient,sender,sender_name,kind,body,created_at,delivered_at) VALUES
      ('from-a','local',NULL,'alice','request','first',1,2),
      ('from-b','local',NULL,'bob','request','second',2,5),
      ('reply','local',NULL,'bob','message','sent',6,NULL),
      ('other','local',NULL,'eve','message','unrelated',7,NULL),
      ('moved','local',NULL,'legacy','request','third',5,6),
      ('near','local','twin','twin','message','local',7,8),
      ('to-near','twin','local','me','message','local',7,8)",
      [],
    )
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO mail_remote(letter,sender,peer,host) VALUES
      ('from-a',?,?,'one'), ('from-b',?,?,'two'),
      ('reply',?,?,'two'), ('moved','twin','old','legacy'),
      ('other',?,?,'one')",
      [a, one, b, two, b, two, sqlight.text(first <> "~other"), one],
    )
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO mail_outbox(id,sender,recipient,sender_name,kind,body,created_at,peer,host,direction) VALUES
      ('to-a','local',?,'me','request','reply',3,?,'one','push'),
      ('to-b','local',?,'me','request','crossed',4,?,'two','push'),
      ('extra','local',?,'me','message','extra',7,?,'one','push'),
      ('else','local',?,'me','message','extra',7,?,'two','push')",
      [a, one, b, two, a, one, sqlight.text(second <> "~other"), two],
    )

  assert mail.owed_requesters(db, "local") == Ok([bob])
  assert mail.crossed(db, "local", bob) == Ok(True)
  assert mail.owes_reply(db, "local", alice) == Ok(False)
  assert mail.owes_reply(db, "local", bob) == Ok(True)
  assert mail.owes_reply(db, alice, "local") == Ok(True)
  assert mail.owes_reply(db, bob, "local") == Ok(False)
  assert open(db) == #([#(bob, "from-b")], [#(alice, "to-a")])
  let assert Ok(counts) = sdk_mail.open_counts(storage.host(db), ["local"])
  assert dict.get(counts, "local") == Ok(#(1, 1))
  let assert Ok(Some(_)) = mail.forwarding_text(db, "to-a")

  let assert Ok(_) =
    store_fixture.write(
      db,
      "UPDATE mail_outbox SET bounced_at = 9 WHERE id = 'to-a'",
      [],
    )
  let assert Ok(_) =
    store_fixture.write(
      db,
      "INSERT INTO mail_outbox(id,sender,recipient,sender_name,kind,body,created_at,peer,host,direction)
      VALUES('answer','local',?,'me','message','done',10,?,'two','push')",
      [b, two],
    )
  assert open(db) == #([], [])
  assert mail.owed_requesters(db, "local") == Ok([])
  runtime.stop(host)
}

fn open(
  db: store.Store,
) -> #(List(#(String, String)), List(#(String, String))) {
  let row = {
    use session <- decode.field("session", decode.string)
    use letter <- decode.field("letter", decode.string)
    decode.success(#(session, letter))
  }
  let summary = {
    use owed <- decode.field("owed", decode.list(row))
    use awaiting <- decode.field("awaiting", decode.list(row))
    decode.success(#(owed, awaiting))
  }
  let assert Ok(value) = mail.letters().open_json(storage.host(db), "local")
  let assert Ok(result) = json.parse(json.to_string(value), summary)
  result
}
