//// Unit checks for `albedo_rolling`'s session deletion guard and `View.folds`
//// accounting across prior-fold and resumed states.

import albedo_model as types
import albedo_model/size
import albedo_rolling
import albedo_rolling/generated/sql/state_sql
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/list
import gleam/option.{None, Some}
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

fn stub_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: unused_query_2,
        summaries: unused_query_2,
        find: unused_query_2,
        all: unused_query_1,
        occupied: unused_query_2,
        standing: unused_query_2,
        importing: unused_query_2,
        info: unused_query_2,
        listing: unused_query_4,
        acp_marker: unused_query_2,
        context_use: unused_query_2,
        prompts_metadata: unused_query_2,
        prompt_snapshot: unused_query_2,
        assistant_name: unused_query_2,
        agent_snapshots: unused_query_2,
        counts_by_cwd: unused_query_2,
        in_origins: unused_query_2,
      ),
      family: core_tables.Family(
        member: unused_query_2,
        children: unused_query_2,
        named: unused_query_3,
        address: unused_query_2,
        remote: unused_query_3,
        started_by: unused_query_2,
        role: unused_query_2,
        set_role: unused_query_3,
        verifier: unused_query_2,
        set_verifier: unused_query_3,
        peer_closed: unused_query_2,
      ),
      transcript: core_tables.Transcript(
        snapshot: unused_query_2,
        source_stats: unused_query_3,
        latest_user_seq: unused_query_4,
        rows_before: unused_query_3,
        seqs: unused_query_4,
        span: unused_query_3,
        image_fits: unused_query_4,
        sources: unused_query_5,
        conversation_page: unused_query_4,
        user_payload: unused_query_3,
        uploads: unused_query_4,
        newest: unused_query_3,
        bounds: unused_query_2,
        window: unused_query_2,
        candidates: unused_query_3,
        holding: unused_query_4,
        payloads: unused_query_4,
      ),
      mail: core_tables.Mail(
        statuses: unused_query_2,
        queued: unused_query_2,
        filed: unused_query_5,
        unfiled_recipients: unused_query_2,
        file: unused_query_3,
        requested: unused_query_2,
        open_counts: unused_query_2,
      ),
      images: core_tables.Images(
        payload: fn(_, _) { Ok(None) },
        insert: fn(_, _) { Ok(Nil) },
      ),
      requests: core_tables.Requests(
        last_turn: unused_query_2,
        outputs: unused_query_3,
      ),
      trace: core_tables.untraced(),
      transfers: core_tables.Transfers(occurrence: unused_query_4),
    )
  let assert Ok(ledger) =
    store.start(":memory:", state_sql.initialise_schema, tables)
  ledger
}

fn unused_query_1(_: a) -> Result(value, String) {
  Error("unused")
}

fn unused_query_2(_: a, _: b) -> Result(value, String) {
  Error("unused")
}

fn unused_query_3(_: a, _: b, _: c) -> Result(value, String) {
  Error("unused")
}

fn unused_query_4(_: a, _: b, _: c, _: d) -> Result(value, String) {
  Error("unused")
}

fn unused_query_5(_: a, _: b, _: c, _: d, _: e) -> Result(value, String) {
  Error("unused")
}

fn wrote(inputs: List(types.Input)) -> List(compaction.Row) {
  list.map(inputs, row.wrote)
}

fn test_context(
  ledger: store.Store,
  session: String,
  prior: compaction.Prior,
) -> compaction.Context {
  let route = size.Route("stub", "stub-model", fn(_) { None })
  compaction.Context(
    canonical_prefix: None,
    session:,
    model: "stub-model",
    source: "src",
    capacity: Some(compaction.Capacity(10_000, "catalog")),
    session_window: None,
    force: False,
    summarize: fn(_) { Error(compaction.Failed("unused")) },
    prior: fn(_) { Ok(prior) },
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { False },
    current: None,
    storage: storage.new(ledger, "rolling", albedo_rolling.tables),
    sizing: compaction.estimated_sizing(route, "", []),
    prefix_revision: fn() { None },
  )
}

pub fn forget_session_succeeds_without_rolling_table_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  assert albedo_rolling.forget_session(db, "missing") == Ok(Nil)
  assert albedo_rolling.truncate(db, "missing") == Ok(Nil)
  let _ = albedo_sqlite.close(db)
  Nil
}

pub fn forget_session_deletes_only_named_session_test() -> Nil {
  let assert Ok(db) = sqlight.open(":memory:")
  let assert Ok(Nil) = state_sql.initialise_schema(db)
  let assert Ok(Nil) =
    state_sql.save_state(
      db:,
      session: Some("s1"),
      summary: "first",
      users: 1,
      source_hash: "h1",
    )
  let assert Ok(Nil) =
    state_sql.save_state(
      db:,
      session: Some("s2"),
      summary: "second",
      users: 1,
      source_hash: "h2",
    )

  assert albedo_rolling.forget_session(db, "s1") == Ok(Nil)
  assert state_sql.load_state(db:, session: "s1") == Ok([])
  assert state_sql.load_state(db:, session: "s2")
    == Ok([state_sql.LoadStateRow("second", 1, "h2")])
  let _ = albedo_sqlite.close(db)
  Nil
}

pub fn project_folds_counts_prior_folds_and_resumed_prefix_test() -> Nil {
  let ledger = stub_store()
  let strategy =
    albedo_rolling.strategy(fn() { Ok(albedo_rolling.Config(None, 80, 25)) })

  // Without a saved rolling summary, View.folds counts prior folds.
  let no_fold_ctx =
    test_context(
      ledger,
      "s-none",
      compaction.Prior([], wrote([types.User("hello")]), Some(0)),
    )
  let assert Ok(no_fold_view) =
    strategy.project(no_fold_ctx, wrote([types.User("hello")]))
  assert no_fold_view.folds == 0

  let prior_folds = wrote([types.User("fold 1"), types.User("fold 2")])
  let with_folds_ctx =
    test_context(
      ledger,
      "s-prior",
      compaction.Prior(prior_folds, wrote([types.User("hello")]), Some(2)),
    )
  let assert Ok(with_folds_view) =
    strategy.project(with_folds_ctx, wrote([types.User("hello")]))
  assert with_folds_view.folds == 2

  // With a resumed summary and user messages evicted, folds = summary(1) + recap(1).
  let evicted_with_user = [types.User("u0"), types.Assistant("a0")]
  let cut = compaction.cut_of(evicted_with_user)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      state_sql.save_state(
        db:,
        session: Some("s-recap"),
        summary: "older summary",
        users: cut.users,
        source_hash: "users:" <> cut.fingerprint,
      )
    })
  let tail = [types.User("u1"), types.Assistant("a1")]
  let resumed_recap_ctx =
    test_context(
      ledger,
      "s-recap",
      compaction.Prior(
        [],
        wrote([types.User("u0"), types.Assistant("a0"), ..tail]),
        Some(0),
      ),
    )
  let assert Ok(recap_view) =
    strategy.project(
      resumed_recap_ctx,
      wrote([types.User("u0"), types.Assistant("a0"), ..tail]),
    )
  assert recap_view.folds == 2

  // With a resumed summary and no user messages evicted (legacy cut), folds = summary(1).
  let evicted_no_user = [types.Assistant("a0")]
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      state_sql.save_state(
        db:,
        session: Some("s-no-recap"),
        summary: "legacy summary",
        users: 1,
        source_hash: compaction.fingerprint(#("src", evicted_no_user)),
      )
    })
  let resumed_plain_ctx =
    test_context(
      ledger,
      "s-no-recap",
      compaction.Prior([], wrote([types.Assistant("a0"), ..tail]), Some(0)),
    )
  let assert Ok(plain_view) =
    strategy.project(resumed_plain_ctx, wrote([types.Assistant("a0"), ..tail]))
  assert plain_view.folds == 1
  assert store.close(ledger) == Ok(Nil)
}
