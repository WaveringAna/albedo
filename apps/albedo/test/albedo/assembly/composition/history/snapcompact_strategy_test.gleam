//// The snapcompact strategy against its contract, outside a daemon: the
//// window it measures against, how many leading inputs of a request it
//// reports as folds, and that `snapcompact-memory` cleans up and folds where
//// the strategy never created the archive table. The strategy reads only a
//// `Context`, so these run with a fixed configuration and no provider.

import albedo/assembly/composition/tool_step_support as tool_step
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_snapcompact/extension as snapcompact
import albedo_ext_snapcompact/generated/sql/extension_sql
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/worktree
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck

fn config(window: Option(Int)) -> snapcompact.Config {
  snapcompact.Config(window, 80, 10, 20, None)
}

fn scope(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "snapcompact", snapcompact.tables)
}

fn context(
  ledger: store.Store,
  session_window: Option(Int),
  catalog: Option(Int),
  force: Bool,
) -> compaction.Context {
  compaction.Context(
    canonical_prefix: None,
    session: "snap",
    model: "model",
    source: "model",
    capacity: option.map(catalog, compaction.Capacity(_, "catalog")),
    session_window:,
    force:,
    summarize: fn(_) {
      Error(compaction.Failed("snapcompact never summarizes"))
    },
    prior: compaction.no_prior,
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { False },
    current: None,
    storage: scope(ledger),
    sizing: compaction.estimated_sizing(
      size.Route("", "model", size.by_bytes),
      "",
      [],
    ),
    prefix_revision: fn() { None },
  )
}

fn history(turns: Int, width: Int) -> List(compaction.Row) {
  list.repeat(Nil, turns)
  |> list.index_map(fn(_, turn) { turn + 1 })
  |> list.flat_map(fn(turn) {
    let n = int.to_string(turn)
    [
      types.User("question " <> n <> " " <> string.repeat("q", width)),
      types.Assistant("answer " <> n <> " " <> string.repeat("a", width)),
    ]
  })
  |> stored
}

fn stored(inputs: List(types.Input)) -> List(compaction.Row) {
  list.index_map(inputs, fn(input, index) {
    transcript.Entry(
      input,
      None,
      None,
      None,
      Some(transcript.SourceRef("s", index + 1)),
      None,
      True,
    )
  })
  |> row.history
  |> result.unwrap([])
}

fn same_suffix(
  history: List(compaction.Row),
  rows: List(compaction.Row),
) -> Int {
  count_same(list.reverse(history), list.reverse(rows), 0)
}

fn count_same(
  a: List(compaction.Row),
  b: List(compaction.Row),
  count: Int,
) -> Int {
  case a, b {
    [x, ..xs], [y, ..ys] ->
      case row.same(x, y) {
        True -> count_same(xs, ys, count + 1)
        False -> count
      }
    _, _ -> count
  }
}

fn window() -> qcheck.Generator(Option(Int)) {
  qcheck.option_from(qcheck.bounded_int(50_000, 400_000))
}

fn archive_store() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    storage.query(scope(ledger), extension_sql.initialise_schema)
  ledger
}

/// The session's window outranks the configured `contextWindowTokens`,
/// which outranks the catalog's: the order every strategy reads them in.
pub fn the_window_is_the_sessions_then_configured_then_catalogs_test() -> Nil {
  let ledger = archive_store()
  use #(session, configured, catalog) <- albedo_property.run(
    100,
    qcheck.tuple3(window(), window(), window()),
  )
  let assert Ok(view) =
    snapcompact.configured_strategy(config(configured)).project(
      context(ledger, session, catalog, False),
      history(3, 100),
    )
  let assert Some(observed) = view.observation
  assert observed.input_limit_tokens
    == option.or(session, option.or(configured, catalog))
}

/// The folds a request reports are exactly the inputs ahead of the history
/// it carries verbatim, so a notes layer lands right after the archive.
pub fn reported_folds_lead_the_request_test() -> Nil {
  use #(turns, compacted) <- albedo_property.run(
    12,
    qcheck.tuple2(qcheck.bounded_int(1, 8), qcheck.bool()),
  )
  let ledger = archive_store()
  let strategy = snapcompact.configured_strategy(config(Some(100_000)))
  let history = history(turns, 3000)
  let assert Ok(_) = case compacted {
    True -> strategy.compact(context(ledger, None, None, True), history)
    False -> Ok(False)
  }
  let assert Ok(view) =
    strategy.project(context(ledger, None, None, False), history)
  assert store.close(ledger) == Ok(Nil)
  let verbatim = same_suffix(history, view.rows)
  assert view.folds == list.length(view.rows) - verbatim
  assert { view.folds > 0 } == { verbatim < list.length(history) }
}

pub fn a_long_output_archives_as_its_size_and_row_test() -> Nil {
  let ledger = archive_store()
  let strategy = snapcompact.configured_strategy(config(Some(100_000)))
  let history =
    [
      types.User("run both"),
      types.ToolOutput("long", string.repeat("x", 201), []),
      types.ToolOutput("short", string.repeat("y", 200), []),
      ..list.map(history(8, 3000), row.input)
    ]
    |> stored
  let assert Ok(True) =
    strategy.compact(context(ledger, None, None, True), history)
  let assert Ok([archive]) =
    storage.reading(scope(ledger), extension_sql.load_archive(
      db: _,
      session: "snap",
    ))
  assert store.close(ledger) == Ok(Nil)
  assert string.contains(archive.text, "¶out long: 201 characters, row 2")
  assert !string.contains(archive.text, "xx")
  assert string.contains(
    archive.text,
    "¶out short: " <> string.repeat("y", 200),
  )
}

/// One frame more or less loses the provider's cache for the whole archive.
pub fn an_archive_shows_the_same_frames_as_the_correction_moves_test() -> Nil {
  let ledger = archive_store()
  let strategy = snapcompact.configured_strategy(config(Some(100_000)))
  let route = size.Route("", "drifting", size.by_bytes)
  let context = fn(force) {
    compaction.Context(
      ..context(ledger, None, None, force),
      sizing: compaction.estimated_sizing(route, "", []),
    )
  }
  let inputs = history(40, 3000)
  let assert Ok(True) = strategy.compact(context(True), inputs)
  let assert Ok(before) = strategy.project(context(False), inputs)
  list.each([4000, 4000, 4000], fn(reported) {
    size.observe(
      route,
      reported,
      types.Request(
        "drifting",
        None,
        [types.User(string.repeat("a", 4000))],
        [],
        None,
        types.defaults,
      ),
    )
  })
  let assert Ok(after) = strategy.project(context(False), inputs)
  assert store.close(ledger) == Ok(Nil)
  assert list.length(before.rows) == list.length(after.rows)
  assert before.rows == after.rows
}

/// A due request used to read the prior folds once per projection and again
/// before saving the archive. Its post-commit view needs the new tail only.
pub fn a_due_visual_request_surveys_once_test() -> Nil {
  let ledger = archive_store()
  let strategy = snapcompact.configured_strategy(config(Some(2000)))
  let base = context(ledger, None, None, False)
  let surveyed = process.new_subject()
  let context =
    compaction.Context(..base, prior: fn(inputs) {
      process.send(surveyed, Nil)
      compaction.no_prior(inputs)
    })
  let task = types.User("finish this task")
  let second = tool_step.step("two", 7000)
  let turn = [task, ..list.append(tool_step.step("one", 7000), second)]
  let inputs = stored(turn)
  let assert Ok(prepared) = compaction.prepare(strategy, [], context, inputs)
  assert prepared.compacted
  let assert Ok(Nil) = process.receive(surveyed, 0)
  assert process.receive(surveyed, 0) == Error(Nil)
  let assert Ok(reloaded) = strategy.project(base, inputs)
  assert prepared.folds == reloaded.folds
  assert prepared.observation == reloaded.observation
  assert compaction.row_inputs(list.drop(reloaded.rows, reloaded.folds - 1))
    == [task, ..second]

  let third = tool_step.step("three", 7000)
  let longer = list.append(turn, third)
  let forced = compaction.Context(..base, force: True)
  let assert Ok(True) = strategy.compact(forced, stored(longer))
  let next = [types.User("continue")]
  let assert Ok(reloaded) =
    strategy.project(base, stored(list.append(longer, next)))
  assert compaction.row_inputs(list.drop(reloaded.rows, reloaded.folds - 1))
    == [task, ..list.append(third, next)]
  assert store.close(ledger) == Ok(Nil)
}

/// `snapcompact-memory` may be installed where `snapcompact` never created
/// the archive table. Deleting or truncating a session there failed on the
/// missing table, rolling back the deletion or the truncation, and another
/// strategy's folds failed every request.
pub fn memory_works_without_the_archive_table_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let memory = snapcompact.memory()
  let assert [clean] =
    list.filter_map(memory.plugins, fn(plugin) {
      case plugin {
        extension.CleanPlugin(clean) -> Ok(clean)
        _ -> Error(Nil)
      }
    })
  let assert [follower] =
    list.filter_map(memory.plugins, fn(plugin) {
      case plugin {
        extension.FollowPlugin(follower) -> Ok(follower)
        _ -> Error(Nil)
      }
    })
  let assert [folds] =
    list.filter_map(memory.plugins, fn(plugin) {
      case plugin {
        extension.FoldPlugin(folds) -> Ok(folds)
        _ -> Error(Nil)
      }
    })
  let memory_scope =
    storage.new(ledger, "snapcompact-memory", snapcompact.tables)
  let assert Ok(#(Ok(Nil), Ok(Nil))) =
    storage.query(memory_scope, fn(db) {
      Ok(#(
        clean(db, "snap"),
        follower(
          follow.Context(db, worktree.no_origins()),
          follow.Truncated("snap", 1),
        ),
      ))
    })
  let inputs = history(2, 10)
  let assert Ok(compaction.Prior([], kept, _)) =
    folds.apply(memory_scope, "snap", compaction.unprojected, inputs)
  assert kept == inputs
  assert store.close(ledger) == Ok(Nil)
}
