//// An old CHECK constraint must not reject new letter kinds or lose delivered
//// mail, the remote senders that cascade from it, or its indexes during the
//// table copy. Current writes cannot create this legacy schema; seed it
//// directly and run the storage owner's upgrade.

import albedo/records/storage/mail
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/letter
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic/decode
import gleam/list
import gleeunit/should
import sqlight

const legacy_schema =
  "
PRAGMA foreign_keys=ON;
CREATE TABLE sessions(id TEXT PRIMARY KEY);
INSERT INTO sessions VALUES('recipient');
CREATE TABLE mail (
 id TEXT PRIMARY KEY,
 recipient TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 sender TEXT REFERENCES sessions(id) ON DELETE SET NULL,
 sender_name TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('task','message','result','unreviewed','webhook')),
 body TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 delivered_at INTEGER,
 attempts INTEGER NOT NULL DEFAULT 0,
 last_error TEXT,
 held_until INTEGER
);
CREATE INDEX mail_pending ON mail(created_at) WHERE delivered_at IS NULL;
CREATE TABLE mail_remote (
 letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,
 sender TEXT NOT NULL,
 peer TEXT NOT NULL,
 host TEXT NOT NULL
) WITHOUT ROWID;
INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at)
VALUES('old-letter','recipient','hook','webhook','old body',1,2);
INSERT INTO mail_remote VALUES('old-letter','far-session','peer','vassago');
CREATE TABLE mail_stops (
 letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,
 reason TEXT NOT NULL,
 detail TEXT
) WITHOUT ROWID;
INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,held_until)
VALUES('held-letter','recipient','agent','unreviewed','unfinished body',3,20);
INSERT INTO mail_stops VALUES('held-letter','error','legacy detail');
"

pub fn old_kinds_are_copied_without_losing_mail_or_indexes_test() -> Nil {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      legacy_schema,
      core_store.tables(),
    )
  mail.initialise(db) |> should.equal(Ok(Nil))
  // Every inbox path must work on the first startup, with foreign keys on.
  mail.active_holds(db, "recipient", 19)
  |> should.equal(Ok([#("held-letter", 20)]))
  store.query(db, fn(connection) {
    albedo_sqlite.rows(
      "PRAGMA foreign_keys",
      on: connection,
      with: [],
      expecting: decode.field(0, decode.int, decode.success),
    )
  })
  |> should.equal(Ok([1]))
  store_fixture.read(db, "PRAGMA foreign_key_check", [], decode.dynamic)
  |> should.equal(Ok([]))
  store_fixture.read(
    db,
    "SELECT reason || ':' || detail FROM mail_stops WHERE letter='held-letter'",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> should.equal(Ok(["error:legacy detail"]))
  let assert Ok([stopped]) =
    store.query(db, fn(connection) {
      mail.history_in(connection, "recipient", ["held-letter"])
    })
  stopped.kind
  |> should.equal(letter.Stopped("agent", letter.Errored("legacy detail")))
  store_fixture.read(
    db,
    "SELECT recipient,kind,body,delivered_at,delivery_owner FROM mail WHERE id='old-letter'",
    [],
    {
      use recipient <- decode.field(0, decode.string)
      use kind <- decode.field(1, decode.string)
      use body <- decode.field(2, decode.string)
      use delivered <- decode.field(3, decode.int)
      use owner <- decode.field(4, decode.string)
      decode.success(#(recipient, kind, body, delivered, owner))
    },
  )
  |> should.equal(Ok([#("recipient", "webhook", "old body", 2, "mail")]))
  let assert Ok(indexes) =
    store_fixture.read(
      db,
      "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='mail'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  list.each(["mail_waiting", "mail_conversation", "mail_outgoing"], fn(name) {
    list.contains(indexes, name) |> should.be_true
  })
  store_fixture.read(
    db,
    "SELECT name FROM sqlite_temp_master
      WHERE name IN ('mail_kept','mail_remote_kept','mail_stops_kept')",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> should.equal(Ok([]))
  store_fixture.read(
    db,
    "SELECT r.sender FROM mail_remote r JOIN mail m ON m.id=r.letter",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> should.equal(Ok(["far-session"]))
  list.each(["event", "request", "note", "job", "shell", "chat"], fn(kind) {
    store_fixture.write(
      db,
      "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at)
       VALUES(?,'recipient','new',?,'hi',3)",
      [sqlight.text(kind), sqlight.text(kind)],
    )
    |> should.equal(Ok(Nil))
  })
  // The remote table still names `mail`, so a new remote letter can be kept.
  store_fixture.write(
    db,
    "INSERT INTO mail_remote VALUES('chat','far','peer','vassago')",
    [],
  )
  |> should.equal(Ok(Nil))
  // Restart neither recopies staged rows nor drops a saved hold.
  mail.initialise(db) |> should.equal(Ok(Nil))
  mail.active_holds(db, "recipient", 19)
  |> should.equal(Ok([#("held-letter", 20)]))
  store_fixture.write(db, "DELETE FROM mail WHERE id='held-letter'", [])
  |> should.equal(Ok(Nil))
  store_fixture.read(db, "SELECT letter FROM mail_stops", [], decode.dynamic)
  |> should.equal(Ok([]))
  assert store.close(db) == Ok(Nil)
}

/// The table as main's daemon created it: events said in their kind when they
/// were read, and there were no queue columns yet.
const main_schema =
  "
CREATE TABLE sessions(id TEXT PRIMARY KEY);
INSERT INTO sessions VALUES('recipient');
CREATE TABLE mail (
 id TEXT PRIMARY KEY,
 recipient TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 sender TEXT REFERENCES sessions(id) ON DELETE SET NULL,
 sender_name TEXT NOT NULL,
 kind TEXT NOT NULL CHECK(kind IN ('task','request','message','result','unreviewed','webhook','event_tool','event_turn')),
 body TEXT NOT NULL,
 created_at INTEGER NOT NULL,
 delivered_at INTEGER,
 delivery_owner TEXT NOT NULL DEFAULT 'mail' CHECK(delivery_owner IN ('mail','input')),
 attempts INTEGER NOT NULL DEFAULT 0,
 last_error TEXT
);
CREATE TABLE mail_remote (
 letter TEXT PRIMARY KEY REFERENCES mail(id) ON DELETE CASCADE,
 sender TEXT NOT NULL,
 peer TEXT NOT NULL,
 host TEXT NOT NULL
) WITHOUT ROWID;
INSERT INTO mail(id,recipient,sender_name,kind,body,created_at) VALUES
 ('a','recipient','discord','event_tool','dm',1),
 ('b','recipient','discord','event_turn','post',2),
 ('c','recipient','hook','webhook','payload',3),
 ('d','recipient','parent','request','ask',4);
"

pub fn main_event_kinds_split_into_kind_and_delivery_test() -> Nil {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      main_schema,
      core_store.tables(),
    )
  mail.initialise(db) |> should.equal(Ok(Nil))
  store_fixture.read(db, "SELECT id,kind,deliver FROM mail ORDER BY id", [], {
    use id <- decode.field(0, decode.string)
    use kind <- decode.field(1, decode.string)
    use deliver <- decode.field(2, decode.string)
    decode.success(#(id, kind, deliver))
  })
  |> should.equal(
    Ok([
      #("a", "event", "steer"),
      #("b", "event", "wait"),
      #("c", "webhook", "wait"),
      #("d", "request", "steer"),
    ]),
  )
  assert store.close(db) == Ok(Nil)
}

pub fn startup_repairs_remote_letters_left_pointing_at_a_retired_mail_table_test() -> Nil {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      main_schema,
      core_store.tables(),
    )
  mail.initialise(db) |> should.equal(Ok(Nil))
  store.query(db, fn(connection) {
    albedo_sqlite.exec(
      "DROP TABLE mail_remote;
      CREATE TABLE mail_remote (
        letter TEXT PRIMARY KEY REFERENCES mail_old_kinds(id) ON DELETE CASCADE,
        sender TEXT NOT NULL, peer TEXT NOT NULL, host TEXT NOT NULL
      ) WITHOUT ROWID;",
      on: connection,
    )
  })
  |> should.equal(Ok(Nil))
  mail.initialise(db) |> should.equal(Ok(Nil))
  store_fixture.write(
    db,
    "INSERT INTO mail_remote VALUES('a','far-session','peer','host')",
    [],
  )
  |> should.equal(Ok(Nil))
  mail.initialise(db) |> should.equal(Ok(Nil))
  store_fixture.read(
    db,
    "SELECT [table] FROM pragma_foreign_key_list('mail_remote') WHERE [from]='letter'",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> should.equal(Ok(["mail"]))
  store_fixture.read(
    db,
    "SELECT letter FROM mail_remote",
    [],
    decode.field(0, decode.string, decode.success),
  )
  |> should.equal(Ok(["a"]))
  assert store.close(db) == Ok(Nil)
}
