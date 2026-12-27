//// Poll histories run through the real store and inbox, including reopening
//// the database. The model keeps delivered IDs and a pending gap warning.
//// Separate properties exercise removal/transfer races, reservation limits,
//// bounded history and rollback when inbox delivery cannot commit.

import albedo/generated/sql/assembly/composition/selection_sql
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_clock
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_ledger as ledger
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/servers/origin
import albedo_model
import albedo_property
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/selection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import qcheck
import sqlight

const session = "events-session"

fn numbers(count: Int) -> List(Int) {
  int.range(from: 1, to: count + 1, with: [], run: fn(values, n) {
    [n, ..values]
  })
  |> list.reverse
}

fn open(path: String) -> #(store.Store, storage.Storage) {
  // Batches reach only sessions where `mcp` is enabled.
  let assert Ok(db) = store_fixture.start(path, core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp"])
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  #(db, scope)
}

/// The check the MCP extension supplies to `accept`.
fn deliverable(scope: storage.Storage) -> ledger.Deliverable {
  fn(connection, session, source) {
    selection.deliverable_in(
      scope,
      connection,
      session,
      origin.extension(source),
    )
  }
}

fn create_session(db: store.Store, id: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      db,
      session_info.Info(
        id,
        "events",
        "/tmp",
        "scripted",
        "m",
        albedo_model.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

fn batch(
  events: List(events_wire.Occurrence),
  cursor: String,
  gap: Bool,
) -> events_wire.Batch {
  events_wire.Batch(events, Some(cursor), gap, False, 10_000)
}

fn occurrence(id: String) -> events_wire.Occurrence {
  events_wire.Occurrence(
    id,
    "changed",
    "2026-11-25T12:00:00Z",
    dynamic.properties([]),
  )
}

fn subscribe(
  scope: storage.Storage,
  owner: String,
  server: String,
  arguments: String,
  limits: ledger.Limits,
) -> Result(ledger.Subscription, String) {
  ledger.create(
    scope,
    owner,
    origin.Configured,
    server,
    "fingerprint",
    "changed",
    arguments,
    None,
    batch([], "start", False),
    limits,
  )
}

fn current(scope: storage.Storage) -> ledger.Subscription {
  let assert Ok([sub]) = ledger.list(scope, session, origin.Configured)
  sub
}

fn bodies(db: store.Store) -> List(#(List(String), Bool)) {
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT body,kind,deliver,sender_name FROM mail WHERE recipient=? ORDER BY position",
      [sqlight.text(session)],
      {
        use body <- decode.field(0, decode.string)
        use kind <- decode.field(1, decode.string)
        use delivery <- decode.field(2, decode.string)
        use sender <- decode.field(3, decode.string)
        decode.success(#(body, kind, delivery, sender))
      },
    )
  list.map(rows, fn(row) {
    assert row.1 == "event"
    assert row.2 == "wait"
    assert row.3 == "mcp:server"
    let lines = string.split(row.0, "\n")
    let assert Ok(payload) = list.last(lines)
    let assert Ok(ids) =
      json.parse(
        payload,
        decode.list(decode.field("eventId", decode.string, decode.success)),
      )
    #(ids, string.contains(row.0, "Warning:"))
  })
}

type Op {
  Poll(ids: List(Int), gap: Bool)
  Restart
}

type Model {
  Model(
    seen: Set(String),
    gap: Bool,
    cursor: String,
    bodies: List(#(List(String), Bool)),
  )
}

pub fn polls_replay_once_and_keep_cursor_and_gap_across_restart_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let poll =
    qcheck.map2(
      qcheck.generic_list(qcheck.bounded_int(0, 6), qcheck.bounded_int(0, 8)),
      qcheck.bool(),
      Poll,
    )
  use history <- albedo_property.run(
    50,
    albedo_property.sequence(
      [
        #(8, poll),
        #(1, qcheck.return(Restart)),
      ],
      1,
      20,
    ),
  )
  let path = scratch.database()
  let #(db, scope) = open(path)
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let #(db, _, _) =
    list.fold(
      history,
      #(db, scope, Model(set.new(), False, "start", [])),
      fn(state, op) {
        let #(db, scope, model) = state
        let #(db, scope, model) = case op {
          Restart -> {
            assert store.close(db) == Ok(Nil)
            let #(db, scope) = open(path)
            #(db, scope, model)
          }
          Poll(ids, gap) -> {
            let ids = list.map(ids, int.to_string)
            let fresh =
              list.unique(ids)
              |> list.filter(fn(id) { !set.contains(model.seen, id) })
            let cursor = model.cursor <> "."
            let assert Ok(_) =
              ledger.accept(
                scope,
                inbox.extension_inbox(),
                deliverable(scope),
                current(scope),
                batch(list.map(ids, occurrence), cursor, gap),
              )
            let warning = gap || model.gap
            let posted = case fresh {
              [] -> model.bodies
              _ -> list.append(model.bodies, [#(fresh, warning)])
            }
            #(
              db,
              scope,
              Model(
                set.union(model.seen, set.from_list(ids)),
                warning && fresh == [],
                cursor,
                posted,
              ),
            )
          }
        }
        assert current(scope).cursor == Some(model.cursor)
        assert current(scope).truncated == model.gap
        assert bodies(db) == model.bodies
        #(db, scope, model)
      },
    )
  assert store.close(db) == Ok(Nil)
  scratch.remove_database(path)
}

/// Checking only durable history permits duplicate IDs within one batch.
/// The minimal counterexample also pins the empty poll's gap warning.
pub fn repeated_ids_in_one_batch_and_empty_gap_do_not_duplicate_or_wake_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([], "gap", True),
    )
  assert bodies(db) == []
  assert current(scope).truncated
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([occurrence("a"), occurrence("a")], "next", False),
    )
  assert bodies(db) == [#(["a"], True)]
  assert !current(scope).truncated
  assert store.close(db) == Ok(Nil)
}

pub fn removed_moved_importing_and_stale_polls_cannot_post_test() -> Nil {
  use mode <- albedo_property.run(20, qcheck.bounded_int(0, 3))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) = case mode {
    0 -> ledger.remove(scope, session, sub.id) |> result.replace(Nil)
    1 ->
      store_fixture.write(
        db,
        "UPDATE sessions SET moved='elsewhere' WHERE id=?",
        [sqlight.text(session)],
      )
    2 ->
      store_fixture.write(
        db,
        "UPDATE sessions SET stage='importing' WHERE id=?",
        [sqlight.text(session)],
      )
    _ ->
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        sub,
        batch([], "advanced", False),
      )
      |> result.replace(Nil)
  }
  let late =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "bad", False),
    )
  case mode {
    3 -> {
      assert late == Ok(ledger.Skipped)
    }
    _ -> {
      assert result.is_error(late)
    }
  }
  assert bodies(db) == []
  case mode {
    0 -> {
      assert ledger.list(scope, session, origin.Configured) == Ok([])
    }
    3 -> {
      assert current(scope).cursor == Some("advanced")
    }
    _ -> {
      assert current(scope).cursor == Some("start")
    }
  }
  assert store.close(db) == Ok(Nil)
}

/// Regression: with MCP off by default and one session opted in, a disable
/// that commits after the manager chose to poll used to let the ledger post
/// the batch and advance the cursor. The ledger now checks the session's
/// selection in the transaction that would post.
pub fn a_session_that_revoked_its_opt_in_takes_no_batch_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(db)
  let assert Ok(_) = transfers.initialise(db)
  let assert Ok(_) = moves.initialise(db)
  let scope = storage.new(db, "mcp", ledger.tables)
  let assert Ok(_) = inbox.extension_inbox().initialise(scope)
  let assert Ok(_) = ledger.initialise(scope)
  create_session(db, session)
  let assert Ok(_) =
    store.writing(db, fn(conn) {
      use _ <- result.try(extension_sql.create_session_extensions(db: conn))
      selection_sql.set_extension_enabled(
        db: conn,
        session:,
        name: "mcp",
        enabled: 1,
      )
    })
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store.writing(db, selection_sql.set_extension_enabled(
      db: _,
      session:,
      name: "mcp",
      enabled: 0,
    ))
  let assert Ok(ledger.Skipped) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "after-revoke", False),
    )
  assert bodies(db) == []
  assert current(scope).cursor == Some("start")
  assert store.close(db) == Ok(Nil)
}

/// An editor's server's batch is delivered while the session takes
/// `editor-mcp`, whether or not it takes `mcp`, and a configured server's
/// only while it takes `mcp`.
pub fn an_editor_servers_batch_follows_the_editor_extension_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let create = fn(source) {
    ledger.create(
      scope,
      session,
      source,
      "server",
      "fingerprint",
      "changed",
      "{}",
      None,
      batch([], "start", False),
      ledger.default_limits(),
    )
  }
  let assert Ok(_) = create(origin.Editor)
  let assert Ok(_) = create(origin.Configured)
  let accept = fn(source, cursor) {
    let assert Ok([sub]) = ledger.list(scope, session, source)
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence(cursor)], cursor, False),
    )
  }
  // Only `mcp` is on: the editor's batch waits.
  assert accept(origin.Editor, "e1") == Ok(ledger.Skipped)
  assert accept(origin.Configured, "c1") == Ok(ledger.Handled)
  // Only `editor-mcp` is on: the configured server's batch waits.
  let assert Ok(_) = store_fixture.publish_defaults(db, ["editor-mcp"])
  assert accept(origin.Editor, "e2") == Ok(ledger.Handled)
  assert accept(origin.Configured, "c2") == Ok(ledger.Skipped)
  assert store.close(db) == Ok(Nil)
}

/// The ids of the subscriptions `table` keeps.
fn ids_in(db: store.Store, table: String) -> List(String) {
  let assert Ok(ids) =
    store_fixture.read(
      db,
      "SELECT id FROM " <> table <> " ORDER BY id",
      [],
      decode.field(0, decode.string, decode.success),
    )
  ids
}

fn create_from(
  scope: storage.Storage,
  source: origin.Source,
  server: String,
  limits: ledger.Limits,
) -> Result(ledger.Subscription, String) {
  ledger.create(
    scope,
    session,
    source,
    server,
    "fingerprint",
    "changed",
    "{}",
    None,
    batch([], "start", False),
    limits,
  )
}

/// An editor's subscription is kept in the editor table and a configured
/// server's in the configured one. A subscribe is never answered with the
/// other source's row, and every write on a row stays in its table.
pub fn each_source_keeps_its_subscriptions_in_its_own_table_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) = store_fixture.publish_defaults(db, ["mcp", "editor-mcp"])
  let create = create_from(scope, _, "server", ledger.default_limits())
  let assert Ok(editor) = create(origin.Editor)
  let assert Ok(configured) = create(origin.Configured)
  assert editor.source == origin.Editor
  assert configured.source == origin.Configured
  assert editor.id != configured.id
  assert create(origin.Editor) == Ok(editor)
  assert create(origin.Configured) == Ok(configured)
  assert ids_in(db, "mcp_editor_event_subscriptions") == [editor.id]
  assert ids_in(db, "mcp_event_subscriptions") == [configured.id]
  let assert Ok(filtered) =
    ledger.set_filter(scope, session, editor.id, Some(filter_source()))
  assert filtered.filtered
  let assert Ok(cleared) = ledger.clear_filter(scope, session, editor.id)
  assert cleared.source == origin.Editor
  let assert Ok(alive) =
    ledger.keep_alive(scope, cleared, albedo_clock.system_ms() + 1000)
  assert ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      alive,
      batch([occurrence("e1")], "editor-cursor", False),
    )
    == Ok(ledger.Handled)
  let assert Ok([advanced]) = ledger.list(scope, session, origin.Editor)
  assert advanced.cursor == Some("editor-cursor")
  assert ledger.get(scope, session, configured.id) == Ok(Some(configured))
  assert ledger.remove(scope, session, editor.id) == Ok(True)
  assert ids_in(db, "mcp_editor_event_subscriptions") == []
  assert ledger.list(scope, session, origin.Configured) == Ok([configured])
  assert ledger.end_session(scope, session) == Ok(1)
  assert store.close(db) == Ok(Nil)
}

/// A session's limit counts both sources' subscriptions, and so does the
/// editor table's storage ceiling.
pub fn limits_count_both_sources_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let create = fn(source, server) {
    create_from(scope, source, server, ledger.Limits(2, 1024))
  }
  let assert Ok(_) = create(origin.Configured, "a")
  let assert Ok(_) = create(origin.Editor, "b")
  assert result.is_error(create(origin.Editor, "c"))
  assert result.is_error(create(origin.Configured, "c"))
  let assert Ok(Nil) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1022) INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) SELECT 'filled-'||v,?,'server','fingerprint','changed','{}',0,0 FROM n",
      [sqlight.text(session)],
    )
  assert result.is_error(
    store_fixture.write(
      db,
      "INSERT INTO mcp_editor_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) VALUES('overflow',?,'server','fingerprint','changed','{}',0,0)",
      [sqlight.text(session)],
    ),
  )
  assert store.close(db) == Ok(Nil)
}

pub fn limits_reserve_paused_entries_and_repeated_create_is_idempotent_test() -> Nil {
  use per_session <- albedo_property.run(12, qcheck.bounded_int(1, 4))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  create_session(db, "second")
  let limits = ledger.Limits(per_session, per_session + 1)
  list.each(numbers(per_session), fn(n) {
    let arguments = "{\"id\":" <> int.to_string(n) <> "}"
    let assert Ok(sub) = subscribe(scope, session, "server", arguments, limits)
    assert subscribe(scope, session, "server", arguments, limits) == Ok(sub)
    let assert Ok(_) =
      ledger.fail(scope, inbox.extension_inbox(), sub, client.Invalid("paused"))
  })
  assert result.is_error(subscribe(scope, session, "server", "{}", limits))
  let assert Ok(_) = subscribe(scope, "second", "server", "{}", limits)
  assert result.is_error(subscribe(
    scope,
    "second",
    "server",
    "{\"new\":1}",
    limits,
  ))
  // The paused entries are never due; the new one is, once its wait passes.
  assert ledger.due_pairs(scope, 0) == Ok([])
  assert ledger.due_pairs(scope, albedo_clock.system_ms() + 60_000)
    == Ok([#("second", origin.ConfiguredServer("server"))])
  assert ledger.polling(scope, session, origin.ConfiguredServer("server"))
    == Ok([])
  assert store.close(db) == Ok(Nil)
}

pub fn failed_cursor_write_rolls_back_the_new_inbox_letter_test() -> Nil {
  use id <- albedo_property.run(10, qcheck.bounded_int(1, 100))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store_fixture.write(
      db,
      "CREATE TRIGGER refuse_event_advance BEFORE UPDATE ON mcp_event_subscriptions BEGIN SELECT RAISE(ABORT, 'injected failure'); END",
      [],
    )
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    sub,
    batch([occurrence(int.to_string(id))], "next", True),
  ))
  assert current(scope) == sub
  assert bodies(db) == []
  let assert Ok(_) =
    store_fixture.write(db, "DROP TRIGGER refuse_event_advance", [])
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence(int.to_string(id))], "next", False),
    )
  assert bodies(db) == [#([int.to_string(id)], False)]
  assert store.close(db) == Ok(Nil)
}

pub fn a_full_inbox_keeps_cursor_and_dedup_unchanged_test() -> Nil {
  use gap <- albedo_property.run(6, qcheck.bool())
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,position,deliver,created_at) SELECT 'full-'||v,?,'outside','event','queued',v,'wait',0 FROM n",
      [sqlight.text(session)],
    )
  assert ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", gap),
    )
    == Error("the session's inbox is full")
  assert current(scope) == sub
  let assert Ok(_) = store_fixture.write(db, "DELETE FROM mail", [])
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", gap),
    )
  assert bodies(db) == [#(["a"], gap)]
  assert store.close(db) == Ok(Nil)
}

pub fn old_letter_replay_does_not_consume_an_undelivered_gap_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let unavailable =
    input.Inbox(..inbox.extension_inbox(), post_in: fn(_, _) { Ok(False) })
  let assert Ok(_) =
    ledger.accept(
      scope,
      unavailable,
      deliverable(scope),
      sub,
      batch([occurrence("a")], "next", True),
    )
  assert current(scope).truncated
  assert bodies(db) == []
  assert store.close(db) == Ok(Nil)
}

pub fn recent_ids_are_bounded_by_count_and_encoded_bytes_test() -> Nil {
  use size <- albedo_property.run(10, qcheck.bounded_int(100, 4000))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  list.each(numbers(4), fn(page) {
    let events =
      list.map(numbers(50), fn(n) {
        occurrence(int.to_string(page * 50 + n) <> string.repeat("x", size))
      })
    let assert Ok(_) =
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        current(scope),
        batch(events, int.to_string(page), False),
      )
    let assert Ok([seen]) =
      store_fixture.read(
        db,
        "SELECT seen FROM mcp_event_subscriptions",
        [],
        decode.field(0, decode.string, decode.success),
      )
    let assert Ok(ids) = json.parse(seen, decode.list(decode.string))
    assert list.length(ids) <= 128
    assert string.code_unit_size(seen) <= 16_384
    let assert Ok(last) = list.last(events)
    assert list.last(ids) == Ok(last.event_id)
    let before = bodies(db)
    // Older IDs in this same page have fallen out of the bounded history;
    // the stable inbox key still prevents a second letter for its replay.
    let assert Ok(_) =
      ledger.accept(
        scope,
        inbox.extension_inbox(),
        deliverable(scope),
        current(scope),
        batch(events, int.to_string(page), True),
      )
    assert bodies(db) == before
    assert current(scope).truncated
  })
  assert store.close(db) == Ok(Nil)
}

pub fn failures_back_off_quota_and_pause_invalid_requests_test() -> Nil {
  use failures <- albedo_property.run(10, qcheck.bounded_int(1, 12))
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(_) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  list.each(numbers(failures), fn(n) {
    let before = albedo_clock.system_ms()
    let assert Ok(_) =
      ledger.fail(
        scope,
        inbox.extension_inbox(),
        current(scope),
        client.Rejected(-32_025, "quota"),
      )
    let sub = current(scope)
    assert sub.status == ledger.Active
    assert sub.failures == n
    assert sub.next_at >= before + 1000
    assert sub.next_at <= albedo_clock.system_ms() + 300_000
  })
  let assert Ok(_) =
    ledger.fail(
      scope,
      inbox.extension_inbox(),
      current(scope),
      client.Rejected(-32_602, "invalid"),
    )
  assert current(scope).status == ledger.Paused
  assert store.close(db) == Ok(Nil)
}

pub fn bootstrap_gap_is_durable_and_bootstrap_occurrences_are_refused_test() -> Nil {
  use gap <- albedo_property.run(8, qcheck.bool())
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    ledger.create(
      scope,
      session,
      origin.Configured,
      "server",
      "fingerprint",
      "changed",
      "{}",
      None,
      batch([], "start", gap),
      ledger.default_limits(),
    )
  assert sub.truncated == gap
  assert bodies(db) == []
  assert result.is_error(ledger.create(
    scope,
    session,
    origin.Configured,
    "other",
    "fingerprint",
    "changed",
    "{}",
    None,
    batch([occurrence("bootstrap")], "start", False),
    ledger.default_limits(),
  ))
  let wrong = events_wire.Occurrence(..occurrence("bad"), name: "another")
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    sub,
    batch([wrong], "bad", gap),
  ))
  assert current(scope) == sub
  assert bodies(db) == []
  assert ledger.remove(scope, "another-session", sub.id) == Ok(False)
  assert store.close(db) == Ok(Nil)
}

pub fn arguments_and_replay_age_are_bounded_at_storage_admission_test() -> Nil {
  use #(size, age) <- albedo_property.run(
    20,
    qcheck.tuple2(
      qcheck.bounded_int(16_373, 16_380),
      qcheck.from_generators(qcheck.return(-1), [
        qcheck.return(0),
        qcheck.return(2_678_400_000),
        qcheck.return(2_678_400_001),
      ]),
    ),
  )
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let arguments = "{\"x\":\"" <> string.repeat("x", size) <> "\"}"
  let accepted =
    ledger.create(
      scope,
      session,
      origin.Configured,
      "server",
      "fingerprint",
      "changed",
      arguments,
      Some(age),
      batch([], "start", False),
      ledger.default_limits(),
    )
  assert result.is_ok(accepted)
    == {
      string.code_unit_size(arguments) <= 16_384
      && age >= 0
      && age <= 2_678_400_000
    }
  assert store.close(db) == Ok(Nil)
}

/// Transfers write rows without ledger.create; the hard storage ceiling must
/// still refuse them rather than hiding a pair beyond the scheduler's limit.
pub fn transfer_style_inserts_cannot_exceed_hard_storage_bounds_test() -> Nil {
  let #(db, _) = open(":memory:")
  list.each(numbers(5), fn(n) {
    create_session(db, "capacity-" <> int.to_string(n))
  })
  let fill = fn(owner: String) {
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1024) INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) SELECT ?||'-'||v,?,'server','fingerprint','changed','{}',0,0 FROM n",
      [sqlight.text(owner), sqlight.text(owner)],
    )
  }
  assert fill("capacity-1") == Ok(Nil)
  let overflow = fn(owner: String) {
    store_fixture.write(
      db,
      "INSERT INTO mcp_event_subscriptions(id,session,server,fingerprint,name,arguments,next_at,created_at) VALUES('overflow',?,'server','fingerprint','changed','{}',0,0)",
      [sqlight.text(owner)],
    )
  }
  assert result.is_error(overflow("capacity-1"))
  list.each(["capacity-2", "capacity-3", "capacity-4"], fn(owner) {
    assert fill(owner) == Ok(Nil)
  })
  assert result.is_error(overflow("capacity-5"))
  assert store.close(db) == Ok(Nil)
}

/// A paused subscription could only come back through unsubscribe and
/// subscribe, which starts from a new cursor and loses what happened since.
pub fn resume_keeps_the_cursor_and_refuses_another_configuration_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      batch([], "kept", False),
    )
  // An active subscription is answered as it is.
  assert ledger.resume(scope, session, sub.id, "fingerprint")
    == Ok(current(scope))
  let assert Ok(_) =
    ledger.fail(
      scope,
      inbox.extension_inbox(),
      current(scope),
      client.Unauthorized("sign in"),
    )
  assert current(scope).status == ledger.Paused
  assert ledger.due_pairs(scope, albedo_clock.system_ms() + 3_600_000) == Ok([])
  assert result.is_error(ledger.resume(scope, session, sub.id, "another"))
  assert result.is_error(ledger.resume(scope, session, "missing", "fingerprint"))
  assert current(scope).status == ledger.Paused
  let assert Ok(resumed) = ledger.resume(scope, session, sub.id, "fingerprint")
  assert resumed == current(scope)
  assert resumed.status == ledger.Active
  assert resumed.cursor == Some("kept")
  assert resumed.failures == 0
  assert resumed.detail == None
  assert ledger.due_pairs(scope, albedo_clock.system_ms())
    == Ok([#(session, origin.ConfiguredServer("server"))])
  assert store.close(db) == Ok(Nil)
}

/// A closed session's subscriptions, paused ones included, held their daemon
/// capacity for good, and a reply to its last poll could still post.
pub fn an_ended_session_frees_its_capacity_and_takes_no_late_reply_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  create_session(db, "second")
  let limits = ledger.Limits(2, 2)
  let assert Ok(active) = subscribe(scope, session, "server", "{}", limits)
  let assert Ok(paused) =
    subscribe(scope, session, "server", "{\"id\":1}", limits)
  let assert Ok(_) =
    ledger.fail(
      scope,
      inbox.extension_inbox(),
      paused,
      client.Invalid("paused"),
    )
  assert result.is_error(subscribe(scope, "second", "server", "{}", limits))
  assert ledger.sessions(scope) == Ok([session])
  assert ledger.end_session(scope, session) == Ok(2)
  assert ledger.list(scope, session, origin.Configured) == Ok([])
  let assert Ok(_) = subscribe(scope, "second", "server", "{}", limits)
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    active,
    batch([occurrence("a")], "late", False),
  ))
  // The pause told the session once; the late poll delivered nothing.
  let assert [_notice] = letters(db)
  assert store.close(db) == Ok(Nil)
}

/// An event type without replay answers a null cursor, so there is no
/// position to have advanced past and its `truncated` is not a gap.
pub fn a_type_without_replay_reports_no_gap_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    ledger.create(
      scope,
      session,
      origin.Configured,
      "server",
      "fingerprint",
      "changed",
      "{}",
      None,
      events_wire.Batch([], None, True, False, 10_000),
      ledger.default_limits(),
    )
  assert !sub.truncated
  let assert Ok(_) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      sub,
      events_wire.Batch([occurrence("a")], None, True, False, 10_000),
    )
  assert bodies(db) == [#(["a"], False)]
  assert !current(scope).truncated
  assert store.close(db) == Ok(Nil)
}

// --- Filters: the kernel decides which occurrences wake the model -----------

/// The frame's subscription, nonce, and event IDs.
fn frame(payload: String) -> #(String, String, List(String)) {
  let decoder = {
    use id <- decode.field("id", decode.string)
    use nonce <- decode.field("nonce", decode.string)
    use ids <- decode.field(
      "events",
      decode.list(decode.field("eventId", decode.string, decode.success)),
    )
    decode.success(#(id, nonce, ids))
  }
  let assert Ok(value) = json.parse(payload, decoder)
  value
}

fn nonce_of(payload: String) -> String {
  let #(_, nonce, _) = frame(payload)
  nonce
}

/// Every letter the session has: its display, the grouping it is filed under,
/// and its body. A pause notice is one of these.
fn letters(db: store.Store) -> List(#(String, String, String)) {
  let decoder = {
    use display <- decode.field(0, decode.optional(decode.string))
    use filed <- decode.field(1, decode.optional(decode.string))
    use body <- decode.field(2, decode.string)
    decode.success(#(option.unwrap(display, ""), option.unwrap(filed, ""), body))
  }
  let assert Ok(rows) =
    store_fixture.read(
      db,
      "SELECT display,key,body FROM mail WHERE recipient=? ORDER BY position",
      [sqlight.text(session)],
      decoder,
    )
  rows
}

fn filter_source() -> String {
  "async def keep(event):\n    return event.data['urgent']\n"
}

/// A filtered subscription holds its cursor and its batch until the kernel
/// decides, and posts only the events the filter kept. A decision that
/// arrives for a batch a later poll replaced is refused.
/// A subscription that waited for its editor says so in `detail`; once a
/// stream says it is alive again, or a filtered batch is held for its
/// kernel, the detail says nothing stale.
pub fn a_live_subscription_drops_the_wait_it_reported_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let server = origin.ConfiguredServer("server")
  let waited = fn() {
    let assert Ok(Nil) = ledger.wait(scope, session, server, "waiting")
    assert current(scope).detail == Some("waiting")
  }
  waited()
  let assert Ok(alive) =
    ledger.keep_alive(scope, current(scope), albedo_clock.system_ms() + 1000)
  assert alive.detail == None
  let assert Ok(_) =
    ledger.set_filter(scope, session, sub.id, Some(filter_source()))
  waited()
  let assert Ok(ledger.Dispatch(_)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([occurrence("a")], "first", False),
    )
  assert current(scope).detail == None
  assert store.close(db) == Ok(Nil)
}

pub fn a_filter_holds_the_batch_until_the_kernel_decides_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(filtered) =
    ledger.set_filter(scope, session, sub.id, Some(filter_source()))
  assert filtered.filtered
  assert filtered.filter == Some(filter_source())
  let before = albedo_clock.system_ms()
  let assert Ok(ledger.Dispatch(payload)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      batch([occurrence("a"), occurrence("b")], "first", False),
    )
  assert bodies(db) == []
  let held = current(scope)
  assert held.pending == Some(json.to_string(payload))
  assert held.cursor == Some("start")
  assert held.next_at >= before + 600_000
  let #(id, nonce, ids) = frame(json.to_string(payload))
  assert id == sub.id
  assert ids == ["a", "b"]
  let assert Ok(decided) =
    ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce,
      ["a"],
    )
  assert decided.cursor == Some("first")
  assert decided.pending == None
  assert bodies(db) == [#(["a"], False)]
  // The batch is committed, so a second decision finds nothing waiting.
  assert ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce,
      [
        "a",
      ],
    )
    == Error("no MCP event batch is waiting for a decision")
  assert bodies(db) == [#(["a"], False)]
  // A later batch needs its own nonce.
  let assert Ok(ledger.Dispatch(second)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      decided,
      batch([occurrence("c")], "second", True),
    )
  assert ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce,
      [
        "c",
      ],
    )
    == Error("stale decision")
  assert current(scope).pending == Some(json.to_string(second))
  assert bodies(db) == [#(["a"], False)]
  let assert Ok(settled) =
    ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce_of(json.to_string(second)),
      ["c"],
    )
  assert settled.cursor == Some("second")
  assert !settled.truncated
  assert bodies(db) == [#(["a"], False), #(["c"], True)]
  // Keeping nothing consumes the batch silently.
  let assert Ok(ledger.Dispatch(third)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      settled,
      batch([occurrence("d")], "third", False),
    )
  let assert Ok(consumed) =
    ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce_of(json.to_string(third)),
      [],
    )
  assert consumed.cursor == Some("third")
  assert consumed.pending == None
  assert bodies(db) == [#(["a"], False), #(["c"], True)]
  assert store.close(db) == Ok(Nil)
}

/// Once a held batch reaches its ten-minute horizon, the next poll replaces it
/// and the nonce from the first frame is refused.
pub fn a_held_batch_is_redispatched_after_its_horizon_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(filtered) = ledger.set_filter(scope, session, sub.id, None)
  let assert Ok(ledger.Dispatch(first)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      batch([occurrence("first")], "first-cursor", False),
    )
  let held = current(scope)
  let first_nonce = nonce_of(json.to_string(first))
  assert ledger.due_pairs(scope, held.next_at - 1) == Ok([])
  assert ledger.due_pairs(scope, held.next_at)
    == Ok([#(session, origin.ConfiguredServer("server"))])
  let assert Ok(ledger.Dispatch(second)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      held,
      batch([occurrence("second")], "second-cursor", False),
    )
  assert ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      first_nonce,
      ["first"],
    )
    == Error("stale decision")
  assert current(scope).pending == Some(json.to_string(second))
  // The replaced batch is read again from the unmoved cursor: no gap.
  assert !current(scope).truncated
  assert store.close(db) == Ok(Nil)
}

/// A held batch of an event type without replay cannot be read again once a
/// later batch replaces it, as when a stream opens again past the decision
/// horizon, or once its filter is cleared, so the subscription reports the
/// gap.
pub fn a_dropped_held_batch_without_replay_reports_a_gap_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let replaced = held_without_replay(scope, "replaced")
  // The reopened stream's confirmation carries no occurrences.
  let assert Ok(ledger.Handled) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      replaced,
      events_wire.Batch([], None, False, False, 10_000),
    )
  let cleared = held_without_replay(scope, "cleared")
  let assert Ok(_) = ledger.clear_filter(scope, session, cleared.id)
  list.each([replaced.id, cleared.id], fn(id) {
    let assert Ok(Some(after)) = ledger.get(scope, session, id)
    assert after.pending == None
    assert after.truncated
  })
  assert store.close(db) == Ok(Nil)
}

/// A subscription to `server`'s event type without replay, holding one batch
/// for its filter.
fn held_without_replay(
  scope: storage.Storage,
  server: String,
) -> ledger.Subscription {
  let assert Ok(sub) =
    ledger.create(
      scope,
      session,
      origin.Configured,
      server,
      "fingerprint",
      "changed",
      "{}",
      None,
      events_wire.Batch([], None, False, False, 10_000),
      ledger.default_limits(),
    )
  let assert Ok(filtered) = ledger.set_filter(scope, session, sub.id, None)
  let assert Ok(ledger.Dispatch(_)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      events_wire.Batch([occurrence("first")], None, False, False, 10_000),
    )
  let assert Ok(Some(held)) = ledger.get(scope, session, sub.id)
  held
}

/// An empty filtered poll advances the cursor without holding anything, the
/// saved source is optional, and clearing the filter delivers again.
pub fn a_filtered_subscription_can_be_cleared_and_stays_bounded_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(filtered) = ledger.set_filter(scope, session, sub.id, None)
  assert filtered.filtered
  assert filtered.filter == None
  let assert Ok(ledger.Handled) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      batch([], "quiet", True),
    )
  let quiet = current(scope)
  assert quiet.cursor == Some("quiet")
  assert quiet.pending == None
  assert quiet.truncated
  assert result.is_error(ledger.set_filter(
    scope,
    session,
    sub.id,
    Some(string.repeat("x", 16_385)),
  ))
  assert result.is_error(ledger.set_filter(scope, session, "missing", None))
  assert result.is_error(ledger.clear_filter(scope, session, "missing"))
  let assert Ok(cleared) = ledger.clear_filter(scope, session, sub.id)
  assert !cleared.filtered
  assert cleared.filter == None
  assert cleared.cursor == Some("quiet")
  let assert Ok(ledger.Handled) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      cleared,
      batch([occurrence("a")], "next", False),
    )
  assert bodies(db) == [#(["a"], True)]
  assert store.close(db) == Ok(Nil)
}

/// Clearing a filter while a batch waits for it drops the batch and polls again
/// at once from the unmoved cursor; the kernel's late answer for that batch
/// neither pauses the now-unfiltered subscription nor delivers twice.
pub fn clearing_a_filter_while_a_batch_is_held_polls_again_now_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(filtered) = ledger.set_filter(scope, session, sub.id, None)
  let assert Ok(ledger.Dispatch(held)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      batch([occurrence("a")], "after-a", False),
    )
  let assert Ok(cleared) = ledger.clear_filter(scope, session, sub.id)
  assert cleared.pending == None
  assert cleared.cursor == sub.cursor
  assert cleared.next_at <= albedo_clock.system_ms()
  // The kernel answers for the dropped batch after the clear.
  let assert Ok(still) =
    ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      sub.id,
      "no filter installed in this kernel",
    )
  assert still.status == ledger.Active
  assert result.is_error(
    ledger.decide(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      session,
      sub.id,
      nonce_of(json.to_string(held)),
      ["a"],
    ),
  )
  assert letters(db) == []
  // The next poll brings the occurrence back, unfiltered.
  let assert Ok(ledger.Handled) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      current(scope),
      batch([occurrence("a")], "after-a", False),
    )
  assert bodies(db) == [#(["a"], False)]
  assert store.close(db) == Ok(Nil)
}

/// Each pause is its own notice: a filter lost again after the session
/// reinstalled it and resumed must still reach the session, with the reason.
pub fn a_filter_lost_again_after_resume_posts_a_new_notice_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) = ledger.set_filter(scope, session, sub.id, Some("filter"))
  let assert Ok(_) =
    ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      sub.id,
      "no filter installed in this kernel",
    )
  let assert Ok(_) = ledger.resume(scope, session, sub.id, "fingerprint")
  let assert Ok(paused) =
    ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      sub.id,
      "filter failed: boom",
    )
  assert paused.status == ledger.Paused
  let assert [#(_, _, first), #(_, _, second)] = letters(db)
  assert string.contains(first, "no filter installed in this kernel")
  assert string.contains(second, "filter failed: boom")
  assert store.close(db) == Ok(Nil)
}

/// A subscription whose filter the kernel lost pauses and says so once, and
/// a paused filter subscription takes no poll.
pub fn a_lost_filter_pauses_once_and_posts_one_notice_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) = ledger.set_filter(scope, session, sub.id, Some("filter"))
  let before = albedo_clock.system_ms()
  let assert Ok(paused) =
    ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      sub.id,
      "kernel restarted",
    )
  assert paused.status == ledger.Paused
  assert paused.detail == Some("event filter lost: kernel restarted")
  assert paused.failures == 1
  assert paused.next_at > before
  let assert [#(display, filed, body)] = letters(db)
  assert display == "MCP Events: filter lost on server"
  assert filed == "mcp:" <> sub.id
  assert string.contains(body, "mcp.events.set_filter")
  assert string.contains(body, "mcp.events.resume")
  let assert Ok(again) =
    ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      sub.id,
      "kernel restarted",
    )
  assert again == paused
  assert list.length(letters(db)) == 1
  assert result.is_error(ledger.accept(
    scope,
    inbox.extension_inbox(),
    deliverable(scope),
    current(scope),
    batch([occurrence("a")], "next", False),
  ))
  assert list.length(letters(db)) == 1
  // A full inbox rolls the pause and the notice back together, so a later
  // attempt can still tell the session.
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,position,deliver,created_at) SELECT 'full-'||v,?,'outside','event','queued',v,'wait',0 FROM n",
      [sqlight.text(session)],
    )
  let assert Ok(_) = ledger.remove(scope, session, sub.id)
  let assert Ok(restored) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(_) = ledger.set_filter(scope, session, restored.id, None)
  assert ledger.filter_lost(
      scope,
      inbox.extension_inbox(),
      session,
      restored.id,
      "kernel restarted",
    )
    == Error("the session's inbox is full")
  assert current(scope).status == ledger.Active
  assert store.close(db) == Ok(Nil)
}

/// A held batch whose kernel could not be reached retries: the subscription
/// stays active with the batch still held and a backoff, and the session is
/// told nothing. Only the kernel's own `filter_lost` pauses it.
pub fn a_held_batch_a_kernel_could_not_take_retries_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  let assert Ok(filtered) = ledger.set_filter(scope, session, sub.id, None)
  let assert Ok(ledger.Dispatch(_)) =
    ledger.accept(
      scope,
      inbox.extension_inbox(),
      deliverable(scope),
      filtered,
      batch([occurrence("a")], "held", False),
    )
  let held = current(scope)
  assert held.pending != None
  let before = albedo_clock.system_ms()
  let assert Ok(Nil) =
    ledger.retry(scope, held, "the kernel could not take the batch: no kernel")
  let retried = current(scope)
  assert retried.status == ledger.Active
  assert retried.failures == 1
  assert retried.pending == held.pending
  assert retried.cursor == held.cursor
  assert retried.detail
    == Some("the kernel could not take the batch: no kernel")
  assert retried.next_at >= before + 1000
  assert letters(db) == []
  // A removed subscription reports the retry as an error rather than pausing.
  let assert Ok(_) = ledger.remove(scope, session, sub.id)
  assert result.is_error(ledger.retry(scope, retried, "gone"))
  assert store.close(db) == Ok(Nil)
}

/// A terminal poll failure pauses the subscription and says so once, with the
/// failure and how to resume; a transient failure only backs off.
pub fn a_terminal_failure_pauses_and_posts_one_notice_test() -> Nil {
  let #(db, scope) = open(":memory:")
  create_session(db, session)
  let assert Ok(sub) =
    subscribe(scope, session, "server", "{}", ledger.default_limits())
  // A transient failure retries and tells the session nothing.
  let assert Ok(_) =
    ledger.fail(
      scope,
      inbox.extension_inbox(),
      sub,
      client.Rejected(-32_025, "quota"),
    )
  assert current(scope).status == ledger.Active
  assert letters(db) == []
  let failure = client.Invalid("malformed result")
  let assert Ok(_) =
    ledger.fail(scope, inbox.extension_inbox(), current(scope), failure)
  let paused = current(scope)
  assert paused.status == ledger.Paused
  assert paused.detail
    == Some("the MCP server answered unusably: malformed result")
  let assert [#(display, filed, body)] = letters(db)
  assert display == "MCP Events: subscription paused on server"
  assert filed == "mcp:" <> sub.id
  assert string.contains(body, sub.id)
  assert string.contains(body, "server/changed")
  assert string.contains(body, "malformed result")
  assert string.contains(body, "await mcp.events.resume(id)")
  // A paused subscription refuses a further poll, and repeats no notice.
  assert result.is_error(ledger.fail(
    scope,
    inbox.extension_inbox(),
    paused,
    failure,
  ))
  assert list.length(letters(db)) == 1
  // The same failure after a resume is a new pause.
  let assert Ok(resumed) = ledger.resume(scope, session, sub.id, "fingerprint")
  let assert Ok(_) =
    ledger.fail(scope, inbox.extension_inbox(), resumed, failure)
  assert current(scope).status == ledger.Paused
  assert list.length(letters(db)) == 2
  // A full inbox rolls the pause and the notice back together, so the retry
  // can still tell the session.
  let assert Ok(_) =
    store_fixture.write(
      db,
      "WITH RECURSIVE n(v) AS (SELECT 1 UNION ALL SELECT v+1 FROM n WHERE v<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,position,deliver,created_at) SELECT 'full-'||v,?,'outside','event','queued',v,'wait',0 FROM n",
      [sqlight.text(session)],
    )
  let assert Ok(second) =
    subscribe(scope, session, "other", "{}", ledger.default_limits())
  assert ledger.fail(scope, inbox.extension_inbox(), second, failure)
    == Error("the session's inbox is full")
  let assert Ok(subscriptions) = ledger.list(scope, session, origin.Configured)
  assert list.contains(subscriptions, second)
  assert store.close(db) == Ok(Nil)
}
