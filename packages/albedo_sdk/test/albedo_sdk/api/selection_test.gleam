//// Property and unit checks for `albedo_sdk/selection`'s effective session
//// activation (`session_enabled`) and standing-gated delivery (`deliverable`).

import albedo_property
import albedo_sdk/capability
import albedo_sdk/core_tables
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/selection
import albedo_sdk/session_info.{type Standing, Standing}
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/table_fixture
import albedo_sqlite
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck

type Case {
  Case(
    global_default: Bool,
    override: Option(Bool),
    standing: Option(Standing),
    permitted: Bool,
  )
}

fn case_gen() -> qcheck.Generator(Case) {
  let override =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(True)),
      qcheck.return(Some(False)),
    ])
  let standing =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(Standing(importing: False, moved: False))),
      qcheck.return(Some(Standing(importing: True, moved: False))),
      qcheck.return(Some(Standing(importing: False, moved: True))),
      qcheck.return(Some(Standing(importing: True, moved: True))),
    ])
  qcheck.map4(qcheck.bool(), override, standing, qcheck.bool(), Case)
}

fn open_store(
  global_default: Bool,
  standing: Option(Standing),
  init_tables: Bool,
) -> store.Store {
  let base = table_fixture.tables()
  let tables =
    core_tables.Tables(
      ..base,
      sessions: core_tables.Sessions(..base.sessions, standing: fn(_, _) {
        Ok(standing)
      }),
      images: core_tables.Images(..base.images, insert: fn(_, _) { Ok(Nil) }),
    )
  let configure = case init_tables {
    True -> fn(conn) {
      use _ <- result.try(extension_sql.create_session_extensions(conn))
      grants.publish_in(conn, published(global_default))
    }
    False -> fn(_) { Ok(Nil) }
  }
  let assert Ok(ledger) = store.start(":memory:", configure, tables)
  ledger
}

/// The defaults the daemon publishes when `target` is on by default.
fn published(enabled: Bool) -> List(String) {
  case enabled {
    True -> ["other-extension", "target"]
    False -> ["other-extension"]
  }
}

pub fn session_enabled_and_deliverable_match_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use #(tc, passed) <- albedo_property.run(
    60,
    qcheck.tuple2(case_gen(), qcheck.bool()),
  )
  let ledger = open_store(tc.global_default, tc.standing, True)
  let base = storage.new(ledger, "target", [])
  let db = case tc.permitted {
    True -> storage.declare(base, [capability.Selection])
    False -> storage.declare(base, [])
  }
  write_session_override(ledger, tc.override)
  let expected_enabled = case tc.permitted, tc.override {
    False, _ -> False
    True, Some(value) -> value
    True, None -> tc.global_default
  }
  let expected_deliverable =
    expected_enabled
    && tc.standing == Some(Standing(importing: False, moved: False))
  assert selection.session_enabled(db, "s1", "target") == expected_enabled
  assert selection.deliverable(db, "s1", "target") == expected_deliverable
  // Even an extension declaring only Selection without Sessions reads an
  // arbitrary session's override and standing via an unbound handle.
  list.each(["s1", "other"], fn(session) {
    let other_enabled = case tc.permitted, session == "s1", tc.override {
      False, _, _ -> False
      True, True, Some(value) -> value
      True, _, _ -> tc.global_default
    }
    let other_deliverable =
      other_enabled
      && tc.standing == Some(Standing(importing: False, moved: False))
    assert selection.session_enabled(db, session, "target") == other_enabled
    assert selection.deliverable(db, session, "target") == other_deliverable
  })
  // A default change commits in order with the checks inside a writer
  // transaction: the `_in` forms read the default published on the caller's
  // connection, here `passed`, never a value read before the writer.
  let enabled_in = case tc.permitted, tc.override {
    False, _ -> False
    True, Some(value) -> value
    True, None -> passed
  }
  let assert Ok(Nil) =
    store.writing(ledger, fn(conn) {
      use <- store.transaction(conn)
      let assert Ok(Nil) = grants.publish_in(conn, published(passed))
      assert selection.default_in(db, conn, "target")
        == { tc.permitted && passed }
      assert selection.session_enabled_in(db, conn, "s1", "target")
        == enabled_in
      assert selection.deliverable_in(db, conn, "s1", "target")
        == {
          enabled_in
          && tc.standing == Some(Standing(importing: False, moved: False))
        }
      Ok(Nil)
    })
  assert store.close(ledger) == Ok(Nil)
}

pub fn observing_a_disabled_default_retires_only_inherited_grants_test() -> Nil {
  let ledger = open_store(True, None, True)
  let assert Ok(Nil) =
    store.writing(ledger, fn(conn) {
      let run = fn(sql) { albedo_sqlite.run(sql, on: conn, with: []) }
      let assert Ok(_) = run("CREATE TABLE sessions(id TEXT PRIMARY KEY)")
      let assert Ok(_) =
        run("INSERT INTO sessions(id) VALUES ('explicit'), ('inherited')")
      let assert Ok(_) =
        run("INSERT INTO session_extensions VALUES ('explicit','target',1)")
      let assert Ok(_) =
        run(
          "INSERT INTO session_effective_extension_grants VALUES ('explicit','target','e',1), ('inherited','target','i',1)",
        )
      let token = fn(session) {
        extension_sql.effective_grant(
          db: conn,
          name: "target",
          session:,
          enabled: 1,
        )
        |> albedo_sqlite.optional_first
      }
      assert token("inherited") == Ok(Some("i"))
      let assert Ok(Nil) = grants.observe(conn, "target", False)
      let assert Ok(Nil) = grants.observe(conn, "target", True)
      assert token("inherited") == Ok(None)
      assert token("explicit") == Ok(Some("e"))
      Ok(Nil)
    })
  assert store.close(ledger) == Ok(Nil)
}

fn write_session_override(ledger: store.Store, override: Option(Bool)) -> Nil {
  case override {
    None -> Nil
    Some(value) -> {
      let flag = case value {
        True -> "1"
        False -> "0"
      }
      let assert Ok(_) =
        store.writing(ledger, fn(conn) {
          albedo_sqlite.run(
            "INSERT INTO session_extensions(session,name,enabled) VALUES('s1','target',"
              <> flag
              <> ")",
            on: conn,
            with: [],
          )
        })
      Nil
    }
  }
}

pub fn selection_fails_closed_when_store_table_is_missing_test() -> Nil {
  let ledger =
    open_store(True, Some(Standing(importing: False, moved: False)), False)
  let db =
    storage.declare(storage.new(ledger, "target", []), [capability.Selection])
  assert !selection.session_enabled(db, "s1", "target")
  assert !selection.deliverable(db, "s1", "target")
  assert store.close(ledger) == Ok(Nil)
}

/// Regression: Honcho's Discord delivery checked Discord's selection inside
/// its write transaction, and that check read the global default from
/// `extensions.json` under the settings lock. A settings change holds that
/// lock while it waits for the writer, so each could wait on the other until
/// a timeout dropped the message. The checks a writer transaction makes read
/// SQLite only, so they answer while another process holds the lock.
pub fn in_writer_checks_never_wait_for_the_settings_lock_test() -> Nil {
  let ledger =
    open_store(True, Some(Standing(importing: False, moved: False)), True)
  let db =
    storage.declare(storage.new(ledger, "target", []), [capability.Selection])
  let held = process.new_subject()
  process.spawn(fn() {
    settings_store.lock(
      settings.home(),
      fn() {
        let release = process.new_subject()
        process.send(held, release)
        process.receive(release, 10_000)
      },
      fn(_) { Error(Nil) },
    )
  })
  let assert Ok(release) = process.receive(held, 5000)
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(
      answered,
      selection.with_effective_default(db, fn(conn, enabled) {
        Ok(#(
          enabled,
          selection.default_in(db, conn, "target"),
          selection.session_enabled_in(db, conn, "s1", "target"),
          selection.deliverable_in(db, conn, "s1", "target"),
        ))
      }),
    )
  })
  let outcome = process.receive(answered, 1000)
  process.send(release, Nil)
  assert outcome == Ok(Ok(#(True, True, True, True)))
  assert store.close(ledger) == Ok(Nil)
}
