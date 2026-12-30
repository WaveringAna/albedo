/// Legacy schema migrations preserve titles and event timestamps; E2E uses current schemas.
import albedo/generated/sql/kernel/journal_sql
import albedo/generated/sql/records/history/conversation_sql
import albedo/generated/sql/records/history/history_sql
import albedo/generated/sql/records/storage/migrations/conversation_columns_sql
import albedo/generated/sql/records/storage/sessions/session_configuration_sql
import albedo/generated/sql/records/storage/sessions/session_personas_sql
import albedo/kernel as python
import albedo/kernel/cell_codec
import albedo/kernel/journal
import albedo/records/history/conversation
import albedo/records/history/history as branches
import albedo/records/history/projection
import albedo/records/history/source_pages
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/migrations/session_titles
import albedo/records/storage/operations
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_rows
import albedo/records/storage/submission
import albedo/runtime
import albedo/runtime/services/core_store
import albedo/session/work/session_submission
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/stored_rows
import albedo_model as types
import albedo_sdk/conversation_text
import albedo_sdk/history
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleeunit/should
import sqlight

fn session(id: String) -> conversation.Info {
  session_info.Info(
    id,
    "new session",
    "/tmp",
    "provider",
    "model",
    types.Responses,
    session_info.Idle,
    None,
    None,
    None,
    False,
    None,
    None,
    None,
  )
}

pub fn latest_user_title_survives_restart_and_legacy_migration_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("session"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "session",
      [types.User("earlier title"), types.Assistant("not the title")],
      session_info.Model,
    )
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "session",
      [types.User("  latest\naccepted 👩‍💻  ")],
      session_info.Model,
    )
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "session",
      [
        types.Assistant("must not replace it"),
        types.ToolOutput("call", "output", []),
      ],
      session_info.Idle,
    )
  let assert Ok([before]) = conversation.list(ledger)
  before.title |> should.equal("latest accepted 👩‍💻")

  // Recreate the old schema shape; startup performs this transcript scan once.
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      sqlight.exec(
        "ALTER TABLE sessions DROP COLUMN title; ALTER TABLE sessions DROP COLUMN last_assistant_at",
        db,
      )
    })
  runtime.stop(host)

  let assert Ok(restarted) = runtime.start(path)
  let ledger = runtime.ledger(restarted)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok([after]) = conversation.list(ledger)
  after.title |> should.equal("latest accepted 👩‍💻")
  after.last_assistant_at |> should.equal(None)
  runtime.stop(restarted)
  scratch.remove_database(path)
}

pub fn migration_recovers_placeholder_titles_and_activity_order_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("first"))
  let assert Ok(_) = conversation.create(ledger, session("second"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "second",
      [types.User("older prompt")],
      session_info.Idle,
    )
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "first",
      [types.User("newest prompt")],
      session_info.Idle,
    )
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      sqlight.exec(
        "UPDATE sessions SET title='new session',activity_seq=NULL",
        db,
      )
    })

  // The null activity marker makes this a one-time legacy backfill. It also
  // distinguishes a placeholder title from a real current-session title.
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = session_titles.run(ledger)
  let assert Ok([first, second]) = conversation.list(ledger)
  first.id |> should.equal("first")
  first.title |> should.equal("newest prompt")
  second.id |> should.equal("second")
  second.title |> should.equal("older prompt")
  runtime.stop(host)
  scratch.remove_database(path)
}

pub fn transcript_timestamps_migrate_without_invention_and_roundtrip_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("timestamped"))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "timestamped",
      [types.User("legacy")],
      session_info.Idle,
    )

  // Recreate the legacy transcript shape. Migration adds a nullable column and
  // must not claim to know when this row was accepted.
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      sqlight.exec(
        "ALTER TABLE transcript DROP COLUMN timestamp; ALTER TABLE transcript DROP COLUMN provider; ALTER TABLE transcript DROP COLUMN thought_ms; ALTER TABLE transcript DROP COLUMN phase; ALTER TABLE transcript DROP COLUMN stamped",
        db,
      )
    })
  let assert Ok(_) = conversation.initialise(ledger)
  conversation.load_entries(ledger, "timestamped")
  |> should.equal(
    Ok([
      transcript.Entry(
        types.User("legacy"),
        None,
        None,
        None,
        Some(transcript.SourceRef("timestamped", 1)),
        None,
        False,
      ),
    ]),
  )

  let new_inputs = [types.User("current"), types.Assistant("answer")]
  let assert Ok(timestamp) =
    conversation.commit(ledger, "timestamped", new_inputs, session_info.Idle)
  let assert True = timestamp > 1_000_000_000_000
  let assert Ok(entries) = conversation.load_entries(ledger, "timestamped")
  entries
  |> should.equal([
    transcript.Entry(
      types.User("legacy"),
      None,
      None,
      None,
      Some(transcript.SourceRef("timestamped", 1)),
      None,
      False,
    ),
    transcript.Entry(
      types.User("current"),
      Some(timestamp),
      None,
      None,
      Some(transcript.SourceRef("timestamped", 2)),
      None,
      True,
    ),
    transcript.Entry(
      types.Assistant("answer"),
      Some(timestamp),
      None,
      None,
      Some(transcript.SourceRef("timestamped", 3)),
      None,
      True,
    ),
  ])
  conversation.load(ledger, "timestamped")
  |> should.equal(Ok([types.User("legacy"), ..new_inputs]))

  let assert Ok(snapshot) =
    history.snapshot(storage.host(ledger), "timestamped")
  let range = source_pages.Range(snapshot, source_pages.After(0), 100, 0)
  let assert Ok(page) = source_pages.read_range(ledger, range)
  list.map(page.entries, fn(sourced) { sourced.entry })
  |> should.equal(entries)
  page.has_more |> should.be_false

  runtime.stop(host)
  let assert Ok(restarted) = runtime.start(path)
  let ledger = runtime.ledger(restarted)
  let assert Ok(_) = conversation.initialise(ledger)
  conversation.load_entries(ledger, "timestamped") |> should.equal(Ok(entries))
  source_pages.read_range(ledger, range) |> should.equal(Ok(page))
  runtime.stop(restarted)
  scratch.remove_database(path)
}

/// History merges journal rows and fork snapshots. Neither may publish the
/// private delivery fields, even if a snapshot arrived with them already set.
pub fn delivery_observations_never_enter_the_cell_journal_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.host(ledger)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let assert Ok(_) = journal.initialise(scope)
  let fields =
    "\"activities\":[],\"changes\":[],\"truncated\":false,\"calls\":[\"run\"]"
  let raw =
    "{"
    <> fields
    <> ",\"delivery\":[{}],\"delivery_truncated\":true,\"delivery_late\":[{}]"
    <> ",\"delivery_json_v1\":\"private\"}"
  let assert Ok(trace) = json.parse(raw, decode.dynamic)
  let assert Ok(expected) = json.parse("{" <> fields <> "}", decode.dynamic)
  let assert Ok(_) =
    journal.settle(
      scope,
      "live",
      Error(python.Lost),
      [#("live", trace)],
      Some(#("s", "pass")),
    )
  // A downgraded reader sees the stored v1 payload without any filtering.
  let assert Ok([row]) =
    store.snapshot(ledger, journal_sql.saved_trace(db: _, id: "live"))
  assert cell_codec.unpack_trace(row.payload) == Ok(expected)

  // Simulate older entries with private fields in both sources.
  let assert Ok(_) =
    store.writing(ledger, journal_sql.save_trace_in(
      db: _,
      id: Some("live"),
      payload: cell_codec.pack_trace(trace),
    ))
  let assert Ok(_) =
    store.writing(ledger, history_sql.copy_captured_trace(
      db: _,
      branch: "s",
      traces: json.to_string(json.object([#("copy", json.string(raw))])),
    ))
  let assert Ok(rows) =
    store.snapshot(ledger, conversation.traces_in(_, "s", ["live", "copy"]))
  list.each(["live", "copy"], fn(id) {
    let assert Ok(value) = list.key_find(rows, id)
    assert value == expected
  })
  assert journal.saved_trace(scope, "live") == Some(expected)
  assert store.close(ledger) == Ok(Nil)
}

/// A schedule and an actual prompt both enter the transcript in the user
/// role. Only the identified admission belongs to the human peer.
pub fn conversation_text_follows_admissions_across_empty_pages_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("s"))
  let human =
    submission.Submission(
      "/skill (daemon annotation)",
      "expanded instructions",
      "client",
      submission.Chat,
      [],
      Some("submitted"),
      Some("submitted"),
      Some("/skill"),
      [],
      None,
    )
  let assert Ok(True) =
    mail.post_input(
      ledger,
      input.Input(
        "s",
        input.Daemon("schedule"),
        letter.Input(letter.Typed),
        "expanded scheduler instructions",
        "scheduled prompt",
        letter.Steer,
        input.Once("scheduled"),
      ),
    )
  let assert Ok([schedule]) = inbox.take(ledger, "s", ["scheduled"])
  let command =
    submission.Submission(
      ..human,
      display: "extension output",
      operation_id: Some("command"),
      submission_id: Some("command"),
      title_text: None,
    )
  let submissions = [schedule, human, command]
  session_submission.human_prompt(submissions) |> should.equal(Some("/skill"))
  list.each([human, command], fn(item) {
    let assert Ok(_) = inbox.post(ledger, "s", item.client_id, item)
    Nil
  })
  let assert Ok(#(at, _entries)) =
    conversation.commit_operations(
      ledger,
      "s",
      session_submission.inputs(submissions),
      session_info.Model,
      None,
      [],
      session_submission.commits(submissions, 0),
      [],
      session_submission.kinds(submissions, 0),
      "run",
      "/tmp",
      [],
    )
  let assert Ok(image) =
    types.image("image/png", "iVBORw0KGgoAAAANSUhEUgAAAAIAAAAD", 2, 3, 24)
  let assert Ok(reply_at) =
    conversation.commit(
      ledger,
      "s",
      [types.ToolOutput("tool", "secret", [image]), types.Assistant("reply")],
      session_info.Idle,
    )
  let db = storage.host(ledger)
  let assert Ok(snapshot) = history.snapshot(db, "s")
  let assert Ok(page) =
    source_pages.read_range(
      ledger,
      source_pages.Range(snapshot, source_pages.After(0), 2, 0),
    )
  let assert [automatic, typed] = projection.project(page)
  automatic.input_id |> should.equal(None)
  automatic.turn_type |> should.equal("scheduled")
  automatic.parts |> should.equal([projection.Text("text", "scheduled prompt")])
  typed.turn_type |> should.equal("user")
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "s",
      [types.Assistant("later")],
      session_info.Idle,
    )
  history.conversation_page(db, snapshot, 0, 1)
  |> should.equal(Ok(conversation_text.Page(1, [])))
  history.conversation_page(db, snapshot, 1, 100)
  |> should.equal(
    Ok(
      conversation_text.Page(5, [
        conversation_text.Message(
          2,
          Some(at),
          conversation_text.Human,
          "/skill",
        ),
        conversation_text.Message(
          5,
          Some(reply_at),
          conversation_text.Assistant,
          "reply",
        ),
      ]),
    ),
  )
  assert store.close(ledger) == Ok(Nil)
}

pub fn child_handoff_gates_mail_until_release_or_abort_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("parent"))
  list.each(["ready", "lost"], fn(id) {
    let assert Ok(_) =
      conversation.reserve_child(
        ledger,
        session(id),
        "parent",
        id,
        "",
        None,
        None,
      )
    assert conversation.handoff_pending(ledger, id) == Ok(True)
  })
  let post = fn(ledger, id) {
    mail.post(ledger, id, id, Some("parent"), "parent", letter.Task, "work")
  }
  let assert Error(_) = post(ledger, "ready")
  let task =
    letter.Letter(
      "first",
      "ready",
      Some("parent"),
      "parent",
      letter.Task,
      "work",
      1,
    )
  let assert Ok(_) = conversation.finish_handoff(ledger, task)
  let assert Error(_) =
    conversation.finish_handoff(
      ledger,
      letter.Letter(..task, recipient: "lost"),
    )
  runtime.stop(host)

  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok([queued]) = mail.queued(ledger, "ready")
  assert queued.letter == task
  assert conversation.pending_handoffs(ledger) == Ok(["lost"])
  let assert Ok(_) = conversation.abort_handoff(ledger, "lost")
  assert conversation.pending_handoffs(ledger) == Ok([])
  let assert Error(_) = post(ledger, "lost")
  let assert Ok(_) = post(ledger, "ready")
  runtime.stop(host)
}

/// A transfer's staging session stays hidden until activation and remains
/// discoverable by the daemon as an importing identity.
pub fn importing_session_is_hidden_until_activation_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let settled = session("visible")
  let staged = session("staged")
  let assert Ok(_) = conversation.create(ledger, settled)
  let assert Ok(_) = conversation.create(ledger, staged)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET stage='importing' WHERE id='staged'",
      [],
    )

  conversation.list(ledger) |> should.equal(Ok([settled]))
  store.reading(ledger, session_rows.info(_, "staged"))
  |> should.equal(Ok(None))
  let sessions = session_rows.operations()
  list.each(
    [#(False, False), #(True, False), #(False, True), #(True, True)],
    fn(filters) {
      store.reading(ledger, sessions.listing(_, "", filters.0, filters.1))
      |> should.equal(Ok([#(settled, "")]))
    },
  )
  store.reading(ledger, sessions.importing(_, ["visible", "staged"]))
  |> should.equal(Ok(set.from_list(["staged"])))

  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET stage='idle' WHERE id='staged'",
      [],
    )
  store.reading(ledger, session_rows.info(_, "staged"))
  |> should.equal(Ok(Some(staged)))
  runtime.stop(host)
  scratch.remove_database(path)
}

/// A rejected origin write rolls back the new session, so the same identity
/// can be created with its role and owner once the failure is cleared.
pub fn peer_creation_rolls_back_when_origin_is_refused_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) =
    store.writing(ledger, fn(db) {
      use _ <- result.try(conversation_sql.create_sessions_and_transcript(db:))
      use _ <- result.try(conversation_columns_sql.upgrade_sessions(db:))
      use _ <- result.try(session_personas_sql.initialise_schema(db:))
      session_configuration_sql.upgrade_sessions(db:)
    })
  let caller = session("starter")
  let peer = session("peer")
  let assert Ok(_) = conversation.create(ledger, caller)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER reject_peer_origin BEFORE UPDATE OF started_by ON sessions BEGIN SELECT RAISE(ABORT, 'origin rejected'); END",
      [],
    )

  conversation.create_peer(ledger, peer, caller.id, "reviewer", None, None)
  |> should.equal(Error("origin rejected"))
  store.reading(ledger, session_rows.info(_, peer.id))
  |> should.equal(Ok(None))
  conversation.list(ledger) |> should.equal(Ok([caller]))

  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER reject_peer_origin", [])
  conversation.create_peer(ledger, peer, caller.id, "reviewer", None, None)
  |> should.equal(Ok(Nil))
  store.reading(ledger, session_rows.info(_, peer.id))
  |> should.equal(Ok(Some(peer)))
  store_fixture.read(
    ledger,
    "SELECT started_by, role FROM sessions WHERE id=?",
    [sqlight.text(peer.id)],
    {
      use origin <- decode.field(0, decode.string)
      use role <- decode.field(1, decode.string)
      decode.success(#(origin, role))
    },
  )
  |> should.equal(Ok([#(caller.id, "reviewer")]))
  assert store.close(ledger) == Ok(Nil)
}

/// Moving a pair through each other's positions also moves their saved
/// metadata. A failure at the last update rolls back the earlier writes and
/// leaves the writer ready to retry the same move.
pub fn moving_rows_rolls_back_metadata_and_releases_its_worktable_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("move"))
  let assert Ok(_) =
    store.query(ledger, sqlight.exec(
      "INSERT INTO transcript(seq, session, payload) VALUES (11, 'move', x'41'), (12, 'move', x'42');
     INSERT INTO continuation_markers(operation_id, session, seq, payload)
       VALUES ('first', 'move', 11, x'41'), ('second', 'move', 12, x'42');
     INSERT INTO transcript_quarantine(seq, session, payload, healed_at)
       VALUES (11, 'move', x'61', 0), (12, 'move', x'62', 0);
     CREATE TRIGGER reject_restore BEFORE UPDATE OF seq ON transcript_quarantine
       WHEN OLD.seq < 0 BEGIN SELECT RAISE(ABORT, 'restore rejected'); END;",
      _,
    ))
  let read = fn(sql) {
    store_fixture.read(
      ledger,
      sql,
      [],
      decode.field(0, decode.string, decode.success),
    )
  }
  let payloads =
    "SELECT hex(payload) FROM transcript WHERE session='move' ORDER BY seq"
  let markers =
    "SELECT operation_id FROM continuation_markers WHERE session='move' ORDER BY seq"
  let quarantine =
    "SELECT hex(payload) FROM transcript_quarantine WHERE session='move' ORDER BY seq"
  let assert_no_worktable = fn() {
    store.query(ledger, fn(db) {
      store_fixture.one(
        db,
        "SELECT COUNT(*) FROM temp.sqlite_schema WHERE name = 'transcript_move_map'",
        [],
        decode.field(0, decode.int, decode.success),
        "missing count",
      )
    })
    |> should.equal(Ok(0))
  }

  let moves = [#(11, 12), #(12, 11)]
  conversation.move_rows(ledger, "move", moves)
  |> should.equal(Error("restore rejected"))
  read(payloads) |> should.equal(Ok(["41", "42"]))
  read(markers) |> should.equal(Ok(["first", "second"]))
  read(quarantine) |> should.equal(Ok(["61", "62"]))
  assert_no_worktable()

  let assert Ok(_) =
    store_fixture.write(ledger, "DROP TRIGGER reject_restore", [])
  conversation.move_rows(ledger, "move", moves) |> should.equal(Ok(Nil))
  read(payloads) |> should.equal(Ok(["42", "41"]))
  read(markers) |> should.equal(Ok(["second", "first"]))
  read(quarantine) |> should.equal(Ok(["62", "61"]))
  assert_no_worktable()
  assert store.close(ledger) == Ok(Nil)
}

fn tool_call(id: String) -> types.Input {
  types.Replay(types.replay_item(
    types.Responses,
    dynamic.properties([
      #(dynamic.string("type"), dynamic.string("function_call")),
      #(dynamic.string("id"), dynamic.string("fc_" <> id)),
      #(dynamic.string("call_id"), dynamic.string(id)),
      #(dynamic.string("name"), dynamic.string("python")),
      #(dynamic.string("arguments"), dynamic.string("{}")),
    ]),
  ))
}

/// The call ids, preview and count of unindexed rows of the one session.
fn indexed(ledger: store.Store) -> #(List(String), String, Int) {
  let assert Ok(calls) =
    store_fixture.read(
      ledger,
      "SELECT call_id FROM transcript_calls ORDER BY seq",
      [],
      decode.field(0, decode.string, decode.success),
    )
  let assert Ok([#(preview, pending)]) =
    store_fixture.read(
      ledger,
      "SELECT preview_text, (SELECT COUNT(*) FROM transcript WHERE calls_indexed=0 OR summary_indexed=0) FROM sessions",
      [],
      {
        use preview <- decode.field(0, decode.string)
        use pending <- decode.field(1, decode.int)
        decode.success(#(preview, pending))
      },
    )
  #(calls, preview, pending)
}

/// A turn's commit writes each row already marked indexed: a second update of
/// the marks would log a page of the pending index on every commit. A row that
/// is still unmarked at startup gets its metadata and its mark then.
pub fn committed_rows_are_marked_indexed_once_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("indexed"))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER reject_mark BEFORE UPDATE OF calls_indexed, summary_indexed ON transcript BEGIN SELECT RAISE(ABORT, 'marked twice'); END",
      [],
    )
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "indexed",
      [types.User("question"), tool_call("first")],
      session_info.Tool,
    )
  assert indexed(ledger) == #(["first"], "question", 0)

  let assert Ok(_) =
    store.query(ledger, sqlight.exec(
      "DROP TRIGGER reject_mark; DELETE FROM transcript_calls;
       UPDATE sessions SET preview_text='', preview_position=0;
       UPDATE transcript SET calls_indexed=0, summary_indexed=0",
      _,
    ))
  let assert Ok(_) = conversation.initialise(ledger)
  assert indexed(ledger) == #(["first"], "question", 0)
  assert store.close(ledger) == Ok(Nil)
}

/// The first result crosses a page boundary. Another session takes the
/// next position, and the second call has not been indexed yet.
pub fn a_fork_indexes_both_calls_at_their_new_positions_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = store_fixture.publish_defaults(ledger, [])
  let assert Ok(_) = conversation.create(ledger, session("source"))
  let assert Ok(_) = conversation.create(ledger, session("other"))
  let rows = list.repeat(types.Assistant("context"), 511)
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "source",
      list.append(rows, [
        tool_call("first"),
        types.ToolOutput("first", "ok", []),
      ]),
      session_info.Idle,
    )
  let assert Ok(_) =
    conversation.commit(ledger, "other", [types.User("gap")], session_info.Idle)
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "source",
      [
        types.User("question"),
        tool_call("second"),
        types.ToolOutput("second", "ok", []),
      ],
      session_info.Idle,
    )
  let assert Ok(_) =
    store.query(ledger, sqlight.exec(
      "UPDATE transcript SET calls_indexed=0 WHERE seq IN (SELECT seq FROM transcript_calls WHERE call_id='second');
     DELETE FROM transcript_calls WHERE call_id='second'",
      _,
    ))
  let assert Ok(_) = branches.fork(ledger, [], "source", "branch", 517)
  let assert Ok(calls) =
    store_fixture.read(
      ledger,
      "SELECT c.call_id, c.seq-s.preview_position FROM transcript_calls c
     JOIN transcript t ON t.seq=c.seq AND t.session=c.session
     JOIN sessions s ON s.id=t.session WHERE c.session='branch'
     AND t.calls_indexed=1 AND s.preview_text='question' ORDER BY c.seq",
      [],
      {
        use id <- decode.field(0, decode.string)
        use offset <- decode.field(1, decode.int)
        decode.success(#(id, offset))
      },
    )
  assert calls == [#("first", -2), #("second", 1)]
  assert store.close(ledger) == Ok(Nil)
}

/// Compressed rows read the same after everything that copies, moves or cuts
/// them, and each keeps its own size.
pub fn compressed_rows_survive_moves_forks_and_rewinds_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = store_fixture.publish_defaults(ledger, [])
  let assert Ok(_) = conversation.create(ledger, session("source"))
  let long =
    list.repeat(Nil, 300)
    |> list.index_map(fn(_, i) { int.to_string(i) })
    |> string.join(" a long answer ")
  let rows = [
    types.User(long),
    types.Assistant("short"),
    types.Assistant(long),
    types.User("again"),
    types.Assistant(long),
  ]
  let assert Ok(_) =
    conversation.commit(ledger, "source", rows, session_info.Idle)
  let inputs = fn(id) {
    let assert Ok(entries) = conversation.load_entries(ledger, id)
    list.map(entries, fn(entry) { entry.input })
  }
  assert inputs("source") == rows
  assert stored_rows.compressed(ledger) == [1, 3, 5]

  // A short row takes a long one's place, and the other way round.
  assert conversation.move_rows(ledger, "source", [#(2, 3), #(3, 2)]) == Ok(Nil)
  let moved = [
    types.User(long),
    types.Assistant(long),
    types.Assistant("short"),
    types.User("again"),
    types.Assistant(long),
  ]
  assert inputs("source") == moved
  assert stored_rows.compressed(ledger) == [1, 2, 5]

  let assert Ok(_) = branches.fork(ledger, [], "source", "branch", 5)
  assert inputs("branch") == moved
  let assert Ok(_) =
    branches.rewind(ledger, [], "source", "archive", 4, Some(long), None)
  assert inputs("archive") == moved
  let assert [first, second, third, types.User(note)] = inputs("source")
  assert [first, second, third] == list.take(moved, 3)
  assert string.contains(note, long)
  // Three in each copy, and the source's first two and its summary.
  assert list.length(stored_rows.compressed(ledger)) == 9
  let pool_size = fn() {
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM transcript_bodies",
      [],
      decode.field(0, decode.int, decode.success),
    )
  }
  assert pool_size() == Ok([3])
  let assert Ok([8]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM transcript WHERE payload_id IS NOT NULL AND length(payload)=0",
      [],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "DELETE FROM transcript WHERE session IN ('source','branch')",
      [],
    )
  assert inputs("archive") == moved
  assert pool_size() == Ok([3])
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "DELETE FROM transcript WHERE session='archive'",
      [],
    )
  assert pool_size() == Ok([0])
  assert store.close(ledger) == Ok(Nil)
}

/// Rows are inserted already marked, so a commit whose metadata is refused
/// must leave no row behind: startup would never index it.
pub fn refused_call_metadata_rolls_back_its_row_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("refused"))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER reject_call BEFORE INSERT ON transcript_calls BEGIN SELECT RAISE(ABORT, 'call refused'); END",
      [],
    )
  let inputs = [types.User("question"), tool_call("first")]
  assert conversation.commit(ledger, "refused", inputs, session_info.Tool)
    == Error("call refused")
  assert store_fixture.read(
      ledger,
      "SELECT COUNT(*) FROM transcript",
      [],
      decode.field(0, decode.int, decode.success),
    )
    == Ok([0])
  assert store.close(ledger) == Ok(Nil)
}

pub fn activity_at_advances_only_on_user_and_assistant_messages_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, session("moved"))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET activity_at=1000 WHERE id='moved'",
      [],
    )
  let read_activity = fn() {
    let assert Ok([at]) =
      store_fixture.read(
        ledger,
        "SELECT activity_at FROM sessions WHERE id='moved'",
        [],
        decode.field(0, decode.int, decode.success),
      )
    at
  }

  // Tool calls, tool outputs, notes, and turn completion keep activity_at still.
  let assert Ok(_) =
    conversation.commit(
      ledger,
      "moved",
      [tool_call("first"), types.ToolOutput("first", "ok", [])],
      session_info.Model,
    )
  assert read_activity() == 1000

  let assert Ok(_) =
    conversation.commit_notes(
      ledger,
      "moved",
      [#(types.User("job done"), transcript.Note("job", "job done"))],
      session_info.Idle,
    )
  assert read_activity() == 1000

  let assert Ok(_) =
    conversation.finish_turn(
      ledger,
      conversation.RunCompletion(
        session_id: "moved",
        run_id: "run-1",
        stage: session_info.Idle,
        state: operations.Completed,
        outcome: None,
      ),
      fn(_) { Ok(Nil) },
    )
  assert read_activity() == 1000

  // A user message advances activity_at.
  let assert Ok(user_at) =
    conversation.commit(
      ledger,
      "moved",
      [types.User("hello")],
      session_info.Model,
    )
  assert read_activity() == user_at
  assert user_at > 1000

  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET activity_at=2000 WHERE id='moved'",
      [],
    )

  // A visible assistant message advances activity_at.
  let assert Ok(assistant_at) =
    conversation.commit(
      ledger,
      "moved",
      [types.Assistant("hi there")],
      session_info.Idle,
    )
  assert read_activity() == assistant_at
  assert assistant_at > 2000

  assert store.close(ledger) == Ok(Nil)
}
