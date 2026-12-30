//// The built-in daemon cannot install arbitrary test extensions. Probe the
//// cross-extension contract here: schema-before-use, deferred data, order,
//// backup propagation, disabled-but-installed owners, and failure short-circuit.

import albedo/assembly/composition/selection
import albedo/records/storage/inbox
import albedo/records/storage/migrations/conversation_columns
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_file
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/migration
import albedo_sdk/peers
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

pub fn contributed_migrations_keep_their_phases_and_stop_on_failure_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let installed = [
    extension.Extension(
      "owner",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.SchemaMigration("owner-schema", migration.Additive, fn(db) {
            albedo_sqlite.exec(
              "ALTER TABLE owner ADD COLUMN revision INTEGER DEFAULT 1",
              on: db,
            )
          }),
        ),
        extension.MigrationPlugin(
          extension.DataMigration(
            "owner-data",
            migration.Additive,
            fn(ctx: extension.DataMigrationContext) {
              let ledger = storage.ledger(ctx.storage)
              use _ <- result.try(store_fixture.read(
                ledger,
                "SELECT 1 FROM core_ready",
                [],
                decode.dynamic,
              ))
              store_fixture.write(
                ledger,
                "INSERT INTO applied(name,backup) VALUES('owner',?)",
                [sqlight.text(ctx.backup)],
              )
              |> result.replace(1)
            },
          ),
        ),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE owner(id INTEGER); CREATE TABLE applied(name TEXT,backup TEXT)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    ),
    extension.Extension(
      "sibling",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.DataMigration(
            "sibling-data",
            migration.Additive,
            fn(ctx: extension.DataMigrationContext) {
              let ledger = storage.ledger(ctx.storage)
              store_fixture.write(
                ledger,
                "INSERT INTO applied(name,backup) VALUES('sibling',?)",
                [sqlight.text(ctx.backup)],
              )
              |> result.replace(1)
            },
          ),
        ),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        // This initialiser depends on the previous owner's schema upgrade.
        store_fixture.write(ledger, "INSERT INTO owner(revision) VALUES(2)", [])
      }),
      tables: [],
      uses: [],
    ),
  ]
  // Neither extension is enabled for sessions, but both own durable tables.
  let assert Ok(#(_, [])) =
    extension.install(
      installed,
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        peers.empty(),
        extension.unscoped(ledger),
        sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
        editor_mcp.no_servers(),
      ),
    )
  let assert Ok([2]) =
    store_fixture.read(
      ledger,
      "SELECT revision FROM owner",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok([]) =
    store_fixture.read(ledger, "SELECT * FROM applied", [], decode.dynamic)
  let assert Error(_) =
    extension.migrate(installed, ledger, "", worktree.origins(), "/backup")
  let assert Ok([]) =
    store_fixture.read(ledger, "SELECT * FROM applied", [], decode.dynamic)
  let assert Ok(_) =
    store.query(ledger, albedo_sqlite.exec(
      "CREATE TABLE core_ready(id INTEGER)",
      on: _,
    ))
  extension.migrate(installed, ledger, "", worktree.origins(), "/backup")
  |> should.equal(Ok([#("owner-data", 1), #("sibling-data", 1)]))
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT name,backup FROM applied ORDER BY rowid",
      [],
      {
        use name <- decode.field(0, decode.string)
        use backup <- decode.field(1, decode.string)
        decode.success(#(name, backup))
      },
    )
  rows |> should.equal([#("owner", "/backup"), #("sibling", "/backup")])
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_mixed_historical_schema_upgrades_after_a_rolled_back_batch_test() -> Nil {
  let path = scratch.database()
  let assert Ok(ledger) =
    store_fixture.start_with_schema(
      path,
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, provider TEXT, ROLE TEXT);
       CREATE TABLE saved_requests(id INTEGER PRIMARY KEY, run_id TEXT);
       CREATE TABLE transcript(seq INTEGER PRIMARY KEY, provider TEXT, payload BLOB NOT NULL);
       INSERT INTO sessions VALUES('old', 'provider-kept', 'role-kept');
       INSERT INTO saved_requests VALUES(1, 'run-kept');
       INSERT INTO transcript VALUES(1, 'transcript-provider-kept', X'0102');",
      core_store.tables(),
    )
  let assert Error(error) =
    store.writing(ledger, fn(db) {
      store.transaction(db, fn() { conversation_columns.apply(db) })
    })
  assert string.contains(error, "no such table: provider_requests")
  let assert Ok(["id", "provider", "ROLE"]) =
    store_fixture.read(
      ledger,
      "SELECT name FROM pragma_table_info('sessions') ORDER BY cid",
      [],
      decode.field(0, decode.string, decode.success),
    )
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "ALTER TABLE saved_requests RENAME TO provider_requests",
      [],
    )
  list.each([1, 2], fn(_) {
    let assert Ok(Nil) =
      store.writing(ledger, fn(db) {
        store.transaction(db, fn() { conversation_columns.apply(db) })
      })
  })
  let assert Ok([#("provider-kept", 0, "role-kept")]) =
    store_fixture.read(
      ledger,
      "SELECT provider, fast, role FROM sessions",
      [],
      {
        use provider <- decode.field(0, decode.string)
        use fast <- decode.field(1, decode.int)
        use role <- decode.field(2, decode.string)
        decode.success(#(provider, fast, role))
      },
    )
  let assert Ok(["run-kept"]) =
    store_fixture.read(
      ledger,
      "SELECT run_id FROM provider_requests WHERE cost IS NULL",
      [],
      decode.field(0, decode.string, decode.success),
    )
  let assert Ok(["transcript-provider-kept"]) =
    store_fixture.read(
      ledger,
      "SELECT provider FROM transcript_contents WHERE calls_indexed=0 AND stamped=0 AND body=X'0102'",
      [],
      decode.field(0, decode.string, decode.success),
    )
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

/// A breaking migration commits its record before it writes, so a run that
/// fails half way still leaves the home refused by a build without it. An
/// additive one records nothing.
pub fn breaking_migrations_are_recorded_before_they_write_test() -> Nil {
  let path = scratch.database()
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let installed = [
    extension.Extension(
      "owner",
      "",
      [],
      [
        extension.MigrationPlugin(
          extension.SchemaMigration("owner-added", migration.Additive, fn(db) {
            albedo_sqlite.exec("CREATE TABLE added(id INTEGER)", on: db)
          }),
        ),
        extension.MigrationPlugin(
          extension.SchemaMigration(
            "owner-rewritten",
            migration.Breaking,
            fn(db) {
              albedo_sqlite.exec("CREATE TABLE rewritten(id INTEGER)", on: db)
            },
          ),
        ),
        extension.MigrationPlugin(
          extension.DataMigration("owner-moved", migration.Breaking, fn(_) {
            Error("interrupted")
          }),
        ),
      ],
      extension.storage_initialise(fn(_) { Ok(Nil) }),
      tables: [],
      uses: [],
    ),
  ]
  let assert Ok(#(_, [])) =
    extension.install(
      installed,
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        peers.empty(),
        extension.unscoped(ledger),
        sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
        editor_mcp.no_servers(),
      ),
    )
  let assert Error(_) =
    extension.migrate(installed, ledger, "", worktree.origins(), "/backup")
  assert store.close(ledger) == Ok(Nil)
  migration.unknown(path, extension.migration_names(installed))
  |> should.equal(Ok([]))
  migration.unknown(path, ["owner-added"])
  |> should.equal(Ok(["owner-moved", "owner-rewritten"]))
  scratch.remove_database(path)
}

/// Reading a new home's record creates no database there.
pub fn a_new_home_records_nothing_and_stays_unwritten_test() -> Nil {
  let path = scratch.database()
  migration.unknown(path, []) |> should.equal(Ok([]))
  albedo_file.is_regular(path) |> should.be_false
}

/// A daemon that stopped or crashed may leave commits in the write-ahead log
/// alone. The check sees a record there, and leaves the database and both
/// sidecars byte for byte as it found them: a read-write connection would
/// checkpoint the log into the database and delete it on close.
pub fn the_check_reads_a_crashed_homes_log_without_writing_test() -> Nil {
  let live = scratch.database()
  let assert Ok(writer) = sqlight.open(live)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0);",
      writer,
    )
  // The files as a daemon killed now leaves them, the record only in the log.
  let crashed = scratch.database()
  let unindexed = scratch.database()
  let unreadable = scratch.database()
  list.each(["", "-wal", "-shm"], fn(suffix) {
    let assert Ok(_) = copy(live <> suffix, crashed <> suffix)
    let assert Ok(_) = copy(live <> suffix, unindexed <> suffix)
    let assert Ok(_) = copy(live <> suffix, unreadable <> suffix)
  })
  let _ = albedo_sqlite.close(writer)
  scratch.remove_database(live)
  let before = files(crashed)
  migration.unknown(crashed, []) |> should.equal(Ok(["from_the_future"]))
  files(crashed) |> should.equal(before)
  // A build that knows the record then opens the home to write, in the same
  // process: the check's read-only handles must not linger in its way.
  let assert Ok(ledger) = store_fixture.start(crashed, core_store.tables())
  let assert Ok(_) =
    store.query(ledger, albedo_sqlite.exec(
      "CREATE TABLE after_check(id INTEGER)",
      on: _,
    ))
  let assert Ok(_) =
    store.query(ledger, albedo_sqlite.exec(
      "PRAGMA wal_checkpoint(TRUNCATE)",
      on: _,
    ))
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(crashed)

  // Without its index the log cannot be read unwritten: the check fails
  // rather than miss the record, and creates nothing.
  albedo_file.delete(unindexed <> "-shm")
  let before = files(unindexed)
  let assert Error(_) = migration.unknown(unindexed, [])
  files(unindexed) |> should.equal(before)
  scratch.remove_database(unindexed)

  // A log that is there but cannot be read may hold the only copy of the
  // record, so it is not taken for an absent one.
  let assert True = change_mode(unreadable <> "-wal", 0o000) == ok()
  let assert Error(_) = migration.unknown(unreadable, [])
  let assert True = change_mode(unreadable <> "-wal", 0o600) == ok()
  scratch.remove_database(unreadable)
}

/// Another program's last connection closes by checkpointing, deleting the
/// `-shm` index and then the log. A check that looks in between sees a log of
/// commits with no index. It waits for the close to finish and reads the
/// record, rather than refusing the home as if a crash had left it so.
pub fn a_check_that_meets_a_closing_log_waits_for_it_test() -> Nil {
  let live = scratch.database()
  let assert Ok(writer) = sqlight.open(live)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0); PRAGMA wal_checkpoint(TRUNCATE); CREATE TABLE later(id INTEGER);",
      writer,
    )
  // The files mid-close: everything checkpointed, the index already gone,
  // the log not yet.
  let closing = scratch.database()
  list.each(["", "-wal"], fn(suffix) {
    let assert Ok(_) = copy(live <> suffix, closing <> suffix)
  })
  let _ = albedo_sqlite.close(writer)
  scratch.remove_database(live)
  let finish_close = fn() { albedo_file.delete(closing <> "-wal") }
  migration.read_waiting(closing, 3, finish_close)
  |> should.equal(Ok(["from_the_future"]))
  scratch.remove_database(closing)
}

/// A copy that fails leaves nothing under the backup's name, nor its
/// partial, and records nothing: the home is copied again next time.
pub fn a_failed_backup_leaves_nothing_test() -> Nil {
  let path = scratch.database()
  let assert Ok(db) = sqlight.open(path)
  let assert Ok(_) = migration.record(db, "already_run")
  let assert Ok(_) = albedo_sqlite.close(db)
  let backup = path <> ".backups/albedo-before-breaking-1.sqlite"
  albedo_file.ensure_parent(backup)
  // VACUUM INTO refuses a destination that is not empty.
  let assert Ok(_) = write(backup <> migration.partial_suffix, <<"in the way">>)
  let assert Error(_) = migration.back_up(path, ["pending"], backup)
  albedo_file.is_regular(backup) |> should.be_false
  albedo_file.is_regular(backup <> migration.partial_suffix) |> should.be_false
  migration.unknown(path, []) |> should.equal(Ok(["already_run"]))

  // A copy that succeeds is private, and records the pending names.
  let assert Ok(_) = migration.back_up(path, ["pending"], backup)
  albedo_file.is_regular(backup) |> should.be_true
  mode(backup) |> should.equal(0o600)
  mode(path <> ".backups") |> should.equal(0o700)
  migration.unknown(path, []) |> should.equal(Ok(["already_run", "pending"]))
  scratch.remove_database(path)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

/// The permission bits of `path`.
fn mode(path: String) -> Int {
  let assert Ok(info) = read_file_info(path)
  let assert Ok(mode) = decode.run(info, decode.at([7], decode.int))
  int.bitwise_and(mode, 0o777)
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

fn write(path: String, bytes: BitArray) -> Result(Nil, Nil) {
  case write_file(path, bytes) == ok() {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

@external(erlang, "file", "read_file_info")
fn read_file_info(path: String) -> Result(Dynamic, Dynamic)

/// A cleanly stopped home has no log. Reading it creates none, nor an index.
pub fn the_check_leaves_a_stopped_home_without_sidecars_test() -> Nil {
  let path = scratch.database()
  let assert Ok(writer) = sqlight.open(path)
  let assert Ok(_) =
    sqlight.exec(
      "PRAGMA journal_mode=WAL; CREATE TABLE breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL); INSERT INTO breaking_migrations VALUES('from_the_future',0);",
      writer,
    )
  let assert Ok(_) = albedo_sqlite.close(writer)
  let before = files(path)
  before
  |> list.map(fn(entry) { entry.1 })
  |> should.equal([True, False, False])
  migration.unknown(path, ["from_the_future"]) |> should.equal(Ok([]))
  files(path) |> should.equal(before)
  scratch.remove_database(path)
}

/// The database and its sidecars: whether each exists, and its bytes.
fn files(path: String) -> List(#(String, Bool, BitArray)) {
  list.map(["", "-wal", "-shm"], fn(suffix) {
    case albedo_file.read(path <> suffix) {
      Ok(bytes) -> #(suffix, True, bytes)
      Error(Nil) -> #(suffix, False, <<>>)
    }
  })
}

@external(erlang, "file", "copy")
fn copy(from: String, to: String) -> Result(Int, Dynamic)
