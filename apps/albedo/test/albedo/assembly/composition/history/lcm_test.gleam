//// Forks inside condensed nodes must retain only complete child summaries.
//// Fixed graph ranges force fork boundaries that provider compaction cannot pin.

import albedo/records/storage/sessions/family as core_family
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sqlite

import albedo/assembly/composition/extensions
import albedo/assembly/composition/worker_heap_support
import albedo/kernel/commands/python_tool
import albedo/records/history/conversation
import albedo/records/history/history
import albedo/runtime
import albedo_ext_lcm/extension as lcm_extension
import albedo_ext_lcm/memory
import albedo_ext_rolling/extension as rolling_extension
import albedo_lcm as lcm
import albedo_lcm/graph
import albedo_model as types
import albedo_model/size
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

fn host(capacity: Int) -> #(runtime.Runtime, runtime.Session) {
  host_with(capacity, [])
}

/// The route these tests' estimates are made for, taught that the provider
/// counts what the crude measure does, so a test reads sizes it can predict.
fn route() -> size.Route {
  let route = size.Route("", "model", size.by_bytes)
  let request =
    types.Request(
      "model",
      Some(""),
      [types.User("abcd")],
      [],
      None,
      types.defaults,
    )
  list.each([1, 2, 3], fn(_) { size.observe(route, 13, request) })
  route
}

/// Sizing whose request the provider reported at `tokens`. The prompt alone,
/// with no history, is no request a provider reported: it is estimated.
fn reported_sizing(tokens: Int) -> compaction.Sizing {
  let route = route()
  let sizing = compaction.estimated_sizing(route, "", [])
  compaction.Sizing(..sizing, request: fn(inputs) {
    case inputs {
      [] ->
        size.total([size.Estimated(python_pinned(), size.correction(route))])
      _ -> size.total([size.Measured(tokens, size.ReportedUsage)])
    }
  })
}

fn host_with(
  capacity: Int,
  others: List(extension.Extension),
) -> #(runtime.Runtime, runtime.Session) {
  let _ = route()
  let installed = [
    memory.extension(),
    lcm_extension.configured_extension(lcm.Config(Some(capacity), Some(90), 1)),
    rolling_extension.configured_extension(rolling.Config(
      Some(capacity),
      90,
      25,
    )),
    ..others
  ]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, [
        "lcm-memory",
        "coding-lcm",
        ..list.map(others, fn(other) { other.name })
      ]),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "lcm-test",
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
      ),
    )
  let assert Ok(session) = runtime.open_session(host, "lcm-test", "/tmp")
  #(host, session)
}

fn entries(inputs: List(types.Input)) -> List(transcript.Entry) {
  list.index_map(inputs, fn(input, index) {
    transcript.Entry(
      input,
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", index + 1)),
      None,
      True,
    )
  })
}

fn save(host: runtime.Runtime, inputs: List(types.Input)) -> Nil {
  let assert Ok(_) =
    conversation.commit_from(
      runtime.ledger(host),
      "lcm-test",
      inputs,
      session_info.Idle,
      Some("provider"),
    )
  Nil
}

pub fn lcm_fork_inside_summary_reuses_only_complete_child_nodes_test() -> Nil {
  let #(host, _) = host(2000)
  let ledger = runtime.ledger(host)
  let original = [
    types.User("first"),
    types.Assistant("one"),
    types.User("second"),
    types.Assistant("two"),
    types.User("third"),
    types.Assistant("three"),
  ]
  save(host, original)
  let assert Ok([first, second, third, fourth, fifth, sixth]) =
    conversation.load_sources(ledger, "lcm-test")
  let assert Ok(_) =
    graph.save_leaves(lcm_storage(ledger), "lcm-test", [
      graph.Leaf(first.source.seq, second.source.seq, "first unit", False, None),
      graph.Leaf(third.source.seq, fourth.source.seq, "second unit", True, None),
      graph.Leaf(fifth.source.seq, sixth.source.seq, "third unit", False, None),
    ])
  let assert Ok([one, two, three]) =
    graph.frontier(lcm_storage(ledger), "lcm-test")
  let assert Ok(_) =
    graph.save_parent(
      lcm_storage(ledger),
      "lcm-test",
      [one, two, three],
      "all three units",
      False,
      None,
    )

  let followers = runtime.followers(host)
  let assert Ok(_) =
    history.fork(ledger, followers, "lcm-test", "partial", fourth.source.seq)
  let assert Ok([branch_one, branch_two]) =
    graph.frontier(lcm_storage(ledger), "partial")
  branch_one.summary |> should.equal("first unit")
  branch_two.summary |> should.equal("second unit")
  // A fork keeps which summaries were cut off.
  #(branch_one.cut_off, branch_two.cut_off) |> should.equal(#(False, True))
  let assert Ok([_, _, _, branch_fourth]) =
    conversation.load_sources(ledger, "partial")
  graph.last_seq(lcm_storage(ledger), "partial")
  |> should.equal(Ok(branch_fourth.source.seq))

  let assert Ok(_) =
    history.fork(ledger, followers, "lcm-test", "mid-leaf", third.source.seq)
  let assert Ok([only_complete]) =
    graph.frontier(lcm_storage(ledger), "mid-leaf")
  only_complete.summary |> should.equal("first unit")
  let assert Ok([_, middle_second, _]) =
    conversation.load_sources(ledger, "mid-leaf")
  graph.last_seq(lcm_storage(ledger), "mid-leaf")
  |> should.equal(Ok(middle_second.source.seq))
  runtime.stop(host)
}

/// A fork keeps the memories formed ahead of need inside its checkpoint, as
/// a rewind does, with their rows remapped to the branch's; one reaching
/// past the checkpoint stays behind. It holds with or without published
/// nodes to copy.
pub fn lcm_fork_keeps_pending_memories_inside_the_checkpoint_test() -> Nil {
  let #(host, _) = host(2000)
  let ledger = runtime.ledger(host)
  save(host, [
    types.User("first"),
    types.Assistant("one"),
    types.User("second"),
    types.Assistant("two"),
  ])
  let assert Ok([first, second, third, fourth]) =
    conversation.load_sources(ledger, "lcm-test")
  let lcm = lcm_storage(ledger)
  let assert Ok(_) =
    graph.save_pending(
      lcm,
      "lcm-test",
      first.source.seq,
      second.source.seq,
      "inside",
      True,
      Some(7),
    )
  let assert Ok(_) =
    graph.save_pending(
      lcm,
      "lcm-test",
      third.source.seq,
      fourth.source.seq,
      "across",
      False,
      None,
    )
  let followers = runtime.followers(host)
  let assert Ok(_) =
    history.fork(ledger, followers, "lcm-test", "unpublished", third.source.seq)
  let assert Ok([branch_first, branch_second, _]) =
    conversation.load_sources(ledger, "unpublished")
  let assert Ok([kept]) = graph.pending(lcm, "unpublished")
  #(kept.first_seq, kept.last_seq, kept.summary, kept.cut_off, kept.written_by)
  |> should.equal(#(
    branch_first.source.seq,
    branch_second.source.seq,
    "inside",
    True,
    Some(7),
  ))

  let assert Ok(_) =
    graph.save_leaves(lcm, "lcm-test", [
      graph.Leaf(first.source.seq, first.source.seq, "published", False, None),
    ])
  let assert Ok(_) =
    history.fork(ledger, followers, "lcm-test", "published", fourth.source.seq)
  let assert Ok(published) = graph.pending(lcm, "published")
  list.map(published, fn(memory) { memory.summary })
  |> should.equal(["inside", "across"])
  // The source keeps its own.
  let assert Ok(source) = graph.pending(lcm, "lcm-test")
  list.length(source) |> should.equal(2)
  runtime.stop(host)
}

/// Transcript sequences are shared by every session, so another session's row
/// can sit between two of this one's. A memory that starts at "the row after
/// the last covered" then starts on a row that is not this session's, and no
/// fork or rewind could map it. The graph refuses to save such a range, and
/// a graph an older version saved still forks, the start moving to the
/// session's own next row.
pub fn a_range_must_start_and_end_on_the_sessions_own_rows_test() -> Nil {
  let #(host, _) = host(2000)
  let ledger = runtime.ledger(host)
  save(host, [types.User("first"), types.Assistant("one")])
  // Another session writes between this one's rows.
  let assert Ok(_) = conversation.create(ledger, other_session())
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "other",
      [types.User("elsewhere")],
      session_info.Idle,
      Some("provider"),
    )
  save(host, [types.User("second"), types.Assistant("two")])
  let assert Ok([first, second, third, fourth]) =
    conversation.load_sources(ledger, "lcm-test")
  let foreign = second.source.seq + 1
  should.be_true(foreign < third.source.seq)
  let lcm = lcm_storage(ledger)

  // The guard refuses a foreign start, a foreign end, or an inverted range.
  graph.save_pending(
    lcm,
    "lcm-test",
    foreign,
    fourth.source.seq,
    "x",
    False,
    None,
  )
  |> should.be_error
  graph.save_pending(
    lcm,
    "lcm-test",
    fourth.source.seq,
    first.source.seq,
    "inverted",
    False,
    None,
  )
  |> should.be_error
  graph.save_leaves(lcm, "lcm-test", [
    graph.Leaf(first.source.seq, foreign, "x", False, None),
  ])
  |> should.be_error
  graph.save_leaves(lcm, "lcm-test", [
    graph.Leaf(fourth.source.seq, first.source.seq, "inverted", False, None),
  ])
  |> should.be_error
  graph.pending(lcm, "lcm-test") |> should.equal(Ok([]))

  // What an older version saved: a node and a pending memory starting on the
  // foreign row.
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO lcm_compaction_node(session,depth,first_seq,last_seq,summary) VALUES('lcm-test',0,?1,?2,'old-node')",
          on: db,
          with: [sqlight.int(foreign), sqlight.int(third.source.seq)],
        ),
      )
      albedo_sqlite.run(
        "INSERT INTO lcm_pending_memory(session,first_seq,last_seq,summary) VALUES('lcm-test',?1,?2,'old'),('lcm-test',?3,?3,'ok')",
        on: db,
        with: [
          sqlight.int(foreign),
          sqlight.int(fourth.source.seq),
          sqlight.int(first.source.seq),
        ],
      )
    })
  let followers = runtime.followers(host)
  let assert Ok(_) =
    history.fork(ledger, followers, "lcm-test", "branch", fourth.source.seq)
  let assert Ok([_, _, branch_third, _]) =
    conversation.load_sources(ledger, "branch")
  let assert Ok([branch_node]) = graph.frontier(lcm, "branch")
  #(branch_node.summary, branch_node.first_seq)
  |> should.equal(#("old-node", branch_third.source.seq))
  let assert Ok(copied) = graph.pending(lcm, "branch")
  list.map(copied, fn(memory) { #(memory.summary, memory.first_seq) })
  |> list.contains(#("old", branch_third.source.seq))
  |> should.be_true

  // `publish` refuses forged or cross-session pending records, and normalizes
  // a stored legacy pending row's foreign start inside the write transaction.
  graph.publish(
    lcm,
    "lcm-test",
    [
      graph.Pending(
        999_999,
        first.source.seq,
        second.source.seq,
        "fake",
        False,
        None,
      ),
    ],
    [],
  )
  |> should.be_error
  let assert Ok(existing_pending) = graph.pending(lcm, "lcm-test")
  let assert Ok(legacy_pending) =
    list.find(existing_pending, fn(memory) { memory.summary == "old" })
  let assert Ok(Nil) = graph.publish(lcm, "lcm-test", [legacy_pending], [])
  let assert Ok(published_nodes) = graph.frontier(lcm, "lcm-test")
  list.map(published_nodes, fn(node) { #(node.summary, node.first_seq) })
  |> list.contains(#("old", third.source.seq))
  |> should.be_true

  // `save_parent` refuses a child node belonging to another session.
  let assert Ok([other_row]) = conversation.load_sources(ledger, "other")
  let assert Ok(Nil) =
    graph.save_leaves(lcm, "other", [
      graph.Leaf(
        other_row.source.seq,
        other_row.source.seq,
        "other-leaf",
        False,
        None,
      ),
    ])
  let assert Ok([other_node]) = graph.frontier(lcm, "other")
  graph.save_parent(lcm, "lcm-test", [other_node], "cross-session", False, None)
  |> should.be_error
  runtime.stop(host)
}

/// The `lcm_row_references` extension data migration moves foreign `first_seq`
/// values on summary nodes and pending memories to the session's next own row
/// in one pass, skips rows whose next own row exceeds `last_seq`, and is
/// idempotent.
pub fn lcm_row_references_migration_repairs_stale_starts_once_test() -> Nil {
  let #(host, _) = host(2000)
  let ledger = runtime.ledger(host)
  // Another session takes seq 1 before `lcm-test` writes its first row.
  let assert Ok(_) = conversation.create(ledger, other_session())
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "other",
      [types.User("first-in-db")],
      session_info.Idle,
      Some("provider"),
    )
  save(host, [types.User("a"), types.Assistant("b")])
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "other",
      [types.User("between-one"), types.User("between-two")],
      session_info.Idle,
      Some("provider"),
    )
  save(host, [types.User("c"), types.Assistant("d")])
  let assert Ok([r1, r2, r3, r4]) =
    conversation.load_sources(ledger, "lcm-test")
  let assert Ok([other_first, other_mid1, other_mid2]) =
    conversation.load_sources(ledger, "other")
  let lcm = lcm_storage(ledger)
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO lcm_compaction_node(session,depth,first_seq,last_seq,summary) VALUES('lcm-test',0,?1,?2,'own'),('lcm-test',0,?3,?4,'mid-leaf'),('lcm-test',1,?3,?5,'mid-parent')",
          on: db,
          with: [
            sqlight.int(r1.source.seq),
            sqlight.int(r2.source.seq),
            sqlight.int(other_mid1.source.seq),
            sqlight.int(r3.source.seq),
            sqlight.int(r4.source.seq),
          ],
        ),
      )
      albedo_sqlite.run(
        "INSERT INTO lcm_pending_memory(session,first_seq,last_seq,summary) VALUES('lcm-test',?1,?2,'started-at-one'),('lcm-test',?3,?4,'unbounded-foreign'),('lcm-test',?3,?5,'mid-pending')",
        on: db,
        with: [
          sqlight.int(other_first.source.seq),
          sqlight.int(r2.source.seq),
          sqlight.int(other_mid1.source.seq),
          sqlight.int(other_mid2.source.seq),
          sqlight.int(r4.source.seq),
        ],
      )
    })
  let assert Ok(first_run) = runtime.migrate(host, "/tmp", "/tmp/backup")
  list.key_find(first_run, "lcm_row_references")
  |> should.equal(Ok(4))
  let assert Ok(second_run) = runtime.migrate(host, "/tmp", "/tmp/backup")
  list.key_find(second_run, "lcm_row_references")
  |> should.equal(Ok(0))

  let assert Ok(nodes) = graph.frontier(lcm, "lcm-test")
  list.map(nodes, fn(node) { #(node.summary, node.first_seq) })
  |> should.equal([
    #("own", r1.source.seq),
    #("mid-leaf", r3.source.seq),
    #("mid-parent", r3.source.seq),
  ])
  let assert Ok(pending) = graph.pending(lcm, "lcm-test")
  list.map(pending, fn(memory) { #(memory.summary, memory.first_seq) })
  |> should.equal([
    #("started-at-one", r1.source.seq),
    #("unbounded-foreign", other_mid1.source.seq),
    #("mid-pending", r3.source.seq),
  ])
  runtime.stop(host)
}

fn other_session() -> conversation.Info {
  session_info.Info(
    "other",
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

/// A legacy graph retries the column batches and cutoff backfill together.
pub fn legacy_graph_upgrade_rolls_back_and_backfills_cutoffs_once_test() -> Nil {
  let #(host, _) = host(2000)
  let ledger = runtime.ledger(host)
  save(host, list.repeat(types.User("row"), 5))
  let assert Ok(rows) = conversation.load_sources(ledger, "lcm-test")
  let seqs = list.map(rows, fn(row) { row.source.seq })
  let cut = "half a summary\n\n" <> compaction.cut_off_mark
  let quoted = "[part 1 of 2]\n" <> cut <> "\n\n[part 2 of 2]\nthe rest"
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      use _ <- result.try(albedo_sqlite.exec(
        "ALTER TABLE lcm_compaction_node DROP COLUMN voice; ALTER TABLE lcm_compaction_node DROP COLUMN cut_off; ALTER TABLE lcm_compaction_node DROP COLUMN written_by; ALTER TABLE lcm_pending_memory DROP COLUMN cut_off; ALTER TABLE lcm_pending_memory DROP COLUMN written_by; CREATE TRIGGER reject_pending_backfill BEFORE UPDATE ON lcm_pending_memory BEGIN SELECT RAISE(ABORT, 'pending backfill fixture failure'); END;",
        on: db,
      ))
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO lcm_compaction_node(session,depth,first_seq,last_seq,summary) VALUES('lcm-test',0,?3,?3,?1),('lcm-test',0,?4,?4,?2),('lcm-test',0,?5,?5,'complete')",
          on: db,
          with: [
            sqlight.text(cut),
            sqlight.text(quoted),
            sqlight.int(at(seqs, 0)),
            sqlight.int(at(seqs, 1)),
            sqlight.int(at(seqs, 2)),
          ],
        ),
      )
      albedo_sqlite.run(
        "INSERT INTO lcm_pending_memory(session,first_seq,last_seq,summary) VALUES('lcm-test',?2,?2,?1)",
        on: db,
        with: [sqlight.text(cut), sqlight.int(at(seqs, 3))],
      )
    })
  graph.initialise(lcm_storage(ledger)) |> should.be_error
  let assert Ok([]) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT name FROM pragma_table_info('lcm_compaction_node') WHERE name IN ('voice','cut_off','written_by') UNION ALL SELECT name FROM pragma_table_info('lcm_pending_memory') WHERE name IN ('cut_off','written_by')",
        on: db,
        with: [],
        expecting: decode.field(0, decode.string, decode.success),
      )
    })
  let assert Ok(Nil) =
    store.query(ledger, albedo_sqlite.exec(
      "DROP TRIGGER reject_pending_backfill",
      on: _,
    ))
  let assert Ok(_) = graph.initialise(lcm_storage(ledger))
  let cut_offs = fn() {
    let assert Ok(frontier) = graph.frontier(lcm_storage(ledger), "lcm-test")
    list.map(frontier, fn(node) { node.cut_off })
  }
  cut_offs() |> should.equal([True, False, False])
  let assert Ok([pending]) = graph.pending(lcm_storage(ledger), "lcm-test")
  pending.cut_off |> should.be_true
  pending.written_by |> should.equal(None)
  let assert Ok(frontier) = graph.frontier(lcm_storage(ledger), "lcm-test")
  list.map(frontier, fn(node) { node.written_by })
  |> should.equal([None, None, None])
  let assert Ok(entries) =
    graph.frontier_with_voices(lcm_storage(ledger), "lcm-test")
  list.map(entries, fn(entry) { entry.1 })
  |> should.equal(["spec", "spec", "spec"])
  // Once the column exists, the text decides nothing.
  let assert Ok(_) =
    graph.save_leaves(lcm_storage(ledger), "lcm-test", [
      graph.Leaf(at(seqs, 4), at(seqs, 4), cut, False, None),
    ])
  let assert Ok(_) = graph.initialise(lcm_storage(ledger))
  cut_offs() |> should.equal([True, False, False, False])
  runtime.stop(host)
}

/// The row at `index` of a list known to be long enough.
fn at(seqs: List(Int), index: Int) -> Int {
  let assert Ok(seq) = list.drop(seqs, index) |> list.first
  seq
}

/// `count` leaves of two rows each, whose summaries are `size` characters,
/// ahead of a verbatim tail; returns the history saved.
fn leaves(host: runtime.Runtime, count: Int, size: Int) -> List(types.Input) {
  let ledger = runtime.ledger(host)
  let raw =
    list.repeat(Nil, count)
    |> list.index_map(fn(_, i) { i })
    |> list.flat_map(fn(i) {
      [
        types.User("u" <> int.to_string(i)),
        types.Assistant("a" <> int.to_string(i)),
      ]
    })
  save(host, raw)
  let assert Ok(sources) = conversation.load_sources(ledger, "lcm-test")
  let assert Ok(_) =
    graph.save_leaves(
      lcm_storage(ledger),
      "lcm-test",
      list.index_map(list.sized_chunk(sources, 2), fn(pair, i) {
        let assert [first, second] = pair
        graph.Leaf(
          first.source.seq,
          second.source.seq,
          "leaf " <> int.to_string(i) <> " " <> string.repeat("s", size),
          False,
          None,
        )
      }),
    )
  // One step: always the verbatim tail, so these tests fold nothing new.
  let tail = [types.User("tail")]
  save(host, tail)
  list.append(raw, tail)
}

pub fn a_frontier_that_fits_is_never_merged_test() -> Nil {
  let #(host, session) = host(100_000)
  let history = leaves(host, 6, 10)
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(_) { panic as "a frontier under the landing target is left alone" },
      history,
    )
  let assert Ok(frontier) =
    graph.frontier(lcm_storage(runtime.ledger(host)), "lcm-test")
  list.map(frontier, fn(node) { node.depth })
  |> should.equal([0, 0, 0, 0, 0, 0])
  runtime.stop(host)
}

pub fn pressure_merges_the_oldest_nodes_and_keeps_the_newest_test() -> Nil {
  let #(host, session) = host(4000)
  let ledger = runtime.ledger(host)
  let history = leaves(host, 6, 1600)
  let assert Ok(before) = graph.frontier(lcm_storage(ledger), "lcm-test")
  let assert Ok(newest) = list.last(before)

  let assert Ok(_) =
    compact(host, session, fn(_) { Ok("the older periods") }, history)
  let assert Ok([oldest, ..] as after) =
    graph.frontier(lcm_storage(ledger), "lcm-test")
  should.be_true(oldest.depth >= 1)
  oldest.summary |> should.equal("the older periods")
  let assert [first, ..] = before
  oldest.first_seq |> should.equal(first.first_seq)
  should.be_true(list.length(after) < list.length(before))
  list.last(after) |> should.equal(Ok(newest))
  runtime.stop(host)
}

pub fn a_lone_node_is_recompressed_at_most_once_and_only_when_it_shrinks_test() -> Nil {
  let #(host, session) = host(4000)
  let ledger = runtime.ledger(host)
  // Big enough that the leaf alone puts the request over the trigger, now
  // that lcm-memory adds no tool schemas to it.
  let history = leaves(host, 1, 7500)
  let assert Ok([only]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  // A rewrite of about the same length is no reduction: nothing is saved.
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(_) { Ok(string.repeat("r", string.code_unit_size(only.summary) - 20)) },
      history,
    )
  graph.frontier(lcm_storage(ledger), "lcm-test") |> should.equal(Ok([only]))
  // A real reduction is kept once, even though the request stays over target.
  let assert Ok(_) =
    compact(host, session, fn(_) { Ok(string.repeat("s", 4000)) }, history)
  let assert Ok([parent]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  parent.depth |> should.equal(1)
  graph.child_nodes(lcm_storage(ledger), parent.id) |> should.equal(Ok([only]))
  runtime.stop(host)
}

pub fn merged_parents_of_any_size_merge_one_depth_up_test() -> Nil {
  let #(host, session) = host(2000)
  let ledger = runtime.ledger(host)
  let history = leaves(host, 4, 10)
  let assert Ok([one, two, three, four]) =
    graph.frontier(lcm_storage(ledger), "lcm-test")
  let assert Ok(_) =
    graph.save_parent(
      lcm_storage(ledger),
      "lcm-test",
      [one, two],
      string.repeat("p", 400),
      False,
      None,
    )
  let assert Ok(_) =
    graph.save_parent(
      lcm_storage(ledger),
      "lcm-test",
      [three],
      string.repeat("q", 2800),
      False,
      None,
    )
  let assert Ok(_) =
    compact(host, session, fn(_) { Ok("both parents") }, history)
  let assert Ok([root, last]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  root.depth |> should.equal(2)
  root.summary |> should.equal("both parents")
  last |> should.equal(four)
  runtime.stop(host)
}

pub fn a_window_beyond_one_request_is_summarized_in_parts_test() -> Nil {
  let #(host, session) = host(1_000_000)
  let ledger = runtime.ledger(host)
  let history =
    list.repeat(Nil, 16)
    |> list.index_map(fn(_, i) { i + 1 })
    |> list.flat_map(fn(i) {
      [
        types.User(int.to_string(i) <> " " <> string.repeat("x", 64_000)),
        types.Assistant("answer"),
      ]
    })
    |> list.append([types.User("tail")])
  save(host, history)
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        case
          string.contains(request.instructions, "This request holds part"),
          string.contains(request.instructions, "consecutive parts")
        {
          True, False -> Ok("one part")
          False, True -> Ok("the whole window")
          _, _ -> panic as "a window over the input limit is never sent whole"
        }
      },
      history,
    )
  let assert Ok([leaf]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  leaf.summary |> should.equal("the whole window")
  runtime.stop(host)
}

/// A part's worker once captured the whole compaction context, so each of the
/// parts running side by side held its own copy of the session's history.
pub fn a_part_worker_copies_only_what_it_reads_test() -> Nil {
  let #(host, session) = host(1_000_000)
  let history =
    list.repeat(Nil, 16)
    |> list.index_map(fn(_, i) {
      types.User("row " <> int.to_string(i + 1) <> string.repeat(" x", 32_000))
    })
    |> list.append([types.User("tail")])
  save(host, history)
  // The combining request runs in the compaction's own process.
  let parts =
    worker_heap_support.calls(host, session, "lcm-test", history, "one part")
    |> list.filter(fn(call) {
      call.request.purpose == compaction.HistorySummary
    })
  assert list.length(parts) == 2
  assert list.any(parts, fn(call) { mentions(call.request, "row 1 ") })
  assert list.any(parts, fn(call) { mentions(call.request, "row 16 ") })
  list.each(parts, fn(call) {
    assert call.in_worker
    assert call.heap_words < worker_heap_support.ballast_words
  })
  runtime.stop(host)
}

pub fn a_part_cut_at_its_limit_marks_the_combined_summary_cut_off_test() -> Nil {
  let #(host, session) = host(1_000_000)
  let ledger = runtime.ledger(host)
  let history =
    list.repeat(Nil, 16)
    |> list.index_map(fn(_, i) { i + 1 })
    |> list.flat_map(fn(i) {
      [
        types.User(int.to_string(i) <> " " <> string.repeat("x", 64_000)),
        types.Assistant("answer"),
      ]
    })
    |> list.append([types.User("tail")])
  save(host, history)
  let assert Ok(_) =
    runtime.compact_history_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      "",
      fn(request) {
        case
          string.contains(request.instructions, "This request holds part 1")
        {
          True -> Ok(compaction.Summary("the first part, cut", True, None))
          False -> Ok(compaction.Summary("finished", False, None))
        }
      },
      history,
    )
  let assert Ok([leaf]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  leaf.summary |> should.equal("finished")
  leaf.cut_off |> should.be_true
  runtime.stop(host)
}

fn compact(
  host: runtime.Runtime,
  session: runtime.Session,
  summarize: fn(compaction.SummaryRequest) ->
    Result(String, compaction.SummaryError),
  history: List(types.Input),
) -> Result(List(types.Input), String) {
  runtime.compact_history_scoped(
    host,
    runtime.prepared(session),
    "model",
    "model",
    "",
    fn(request) {
      summarize(request) |> result.map(compaction.Summary(_, False, None))
    },
    history,
  )
}

fn mentions(request: compaction.SummaryRequest, text: String) -> Bool {
  list.any(request.evicted, fn(item) {
    case row.input(item) {
      types.User(value) | types.Assistant(value) -> string.contains(value, text)
      _ -> False
    }
  })
}

pub fn the_trigger_reads_the_tokens_the_provider_reported_test() -> Nil {
  let #(host, session) = host(20_000)
  let history = [
    types.User("the task"),
    ..list.flat_map([1, 2, 3, 4], fn(i) {
      let n = int.to_string(i)
      [
        types.Assistant("look " <> n),
        types.ToolOutput("call-" <> n, string.repeat("r", 4000), []),
      ]
    })
  ]
  save(host, history)
  let prepare = fn(reported) {
    runtime.prepare_view_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      None,
      "",
      fn(_) { Ok(compaction.Summary("folded", False, None)) },
      entries(history),
      False,
      fn(_) { Nil },
      compaction.unprojected,
      fn() { False },
      option.map(reported, reported_sizing),
      compaction.prepare,
    )
  }
  // Under the 90% trigger by albedo's own count, over it by the provider's.
  let assert Ok(quiet) = prepare(None)
  quiet.compacted |> should.be_false
  let assert Ok(due) = prepare(Some(19_000))
  due.compacted |> should.be_true
  runtime.stop(host)
}

pub fn a_leaf_summarizes_its_rows_as_the_requests_provider_reads_them_test() -> Nil {
  let #(host, session) = host(20_000)
  let history = [
    types.User("the task"),
    ..list.flat_map([1, 2, 3, 4], fn(i) {
      let n = int.to_string(i)
      [
        types.Assistant("look " <> n),
        types.ToolOutput("call-" <> n, string.repeat("r", 4000), []),
      ]
    })
  ]
  save(host, history)
  let converted =
    list.index_map(history, fn(input, index) {
      let input = case input {
        types.Assistant(_) -> types.Assistant("converted")
        other -> other
      }
      transcript.Entry(
        input,
        None,
        None,
        None,
        Some(transcript.SourceRef("lcm-test", index + 1)),
        None,
        True,
      )
    })
  let assert Ok(_) =
    runtime.prepare_view_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      None,
      "",
      fn(request) {
        // Every evicted row arrives converted, none as it was written.
        should.be_true(mentions(request, "converted"))
        should.be_false(mentions(request, "look 1"))
        Ok(compaction.Summary("folded", False, None))
      },
      converted,
      True,
      fn(_) { Nil },
      fn(rows) {
        Ok(list.map(rows, fn(_) { row.wrote(types.Assistant("converted")) }))
      },
      fn() { False },
      None,
      compaction.prepare,
    )
  runtime.stop(host)
}

pub fn a_twice_empty_summary_keeps_the_source_verbatim_test() -> Nil {
  let #(host, session) = host(2000)
  let ledger = runtime.ledger(host)
  let history = [
    types.User(
      "<system-note>a background job finished; acknowledge briefly and stay idle.</system-note>",
    ),
    types.Assistant("Nothing needed from it; staying idle."),
    types.User("tail"),
    types.Assistant("tail answer"),
  ]
  save(host, history)

  let assert Ok(_) =
    compact(
      host,
      session,
      fn(_) { Error(compaction.Unfinished(compaction.empty_summary)) },
      history,
    )
  let assert Ok([leaf]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  leaf.summary
  |> string.starts_with(
    "[the summarizer returned nothing; the source kept verbatim]",
  )
  |> should.be_true
  leaf.summary |> string.contains("[user] <system-note>") |> should.be_true
  leaf.summary
  |> string.contains("[assistant] Nothing needed from it; staying idle.")
  |> should.be_true
  runtime.stop(host)
}

pub fn one_compaction_folds_its_whole_window_into_one_leaf_test() -> Nil {
  let #(host, session) = host(100_000)
  let ledger = runtime.ledger(host)
  let turn = fn(name) {
    [
      types.User(name),
      types.Assistant(name <> " " <> string.repeat("x", 16_000)),
    ]
  }
  let history =
    list.flatten([
      turn("first"),
      turn("second"),
      turn("third"),
      [types.User("tail")],
    ])
  save(host, history)

  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        case
          mentions(request, "first"),
          mentions(request, "second"),
          mentions(request, "third")
        {
          True, True, True -> Ok("all three turns")
          _, _, _ -> panic as "the window is summarized in one request"
        }
      },
      history,
    )
  let assert Ok([s1, _, _, _, _, s6, _]) =
    conversation.load_sources(ledger, "lcm-test")
  let assert Ok([leaf]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  #(leaf.first_seq, leaf.last_seq)
  |> should.equal(#(s1.source.seq, s6.source.seq))
  leaf.summary |> should.equal("all three turns")
  runtime.stop(host)
}

pub fn one_long_agentic_turn_folds_its_older_steps_test() -> Nil {
  let #(host, session) = host(100_000)
  let ledger = runtime.ledger(host)
  let step = fn(i) {
    let n = int.to_string(i)
    [
      types.Assistant("work " <> n <> " " <> string.repeat("w", 4000)),
      types.ToolOutput(
        "call-" <> n,
        "result " <> n <> string.repeat("r", 4000),
        [],
      ),
    ]
  }
  let history = [
    types.User("the task"),
    ..list.flat_map([1, 2, 3, 4, 5, 6], step)
  ]
  save(host, history)

  let assert Ok(view) =
    compact(
      host,
      session,
      fn(request) {
        case mentions(request, "work 5"), mentions(request, "work 6") {
          True, False -> Ok("the first five steps")
          _, _ -> panic as "the fold holds every step but the newest"
        }
      },
      history,
    )
  let assert Ok(rows) = conversation.load_sources(ledger, "lcm-test")
  let assert Ok([leaf]) = graph.frontier(lcm_storage(ledger), "lcm-test")
  let assert [first, ..] = rows
  let assert Ok(fifth_result) = list.first(list.drop(rows, 10))
  #(leaf.first_seq, leaf.last_seq)
  |> should.equal(#(first.source.seq, fifth_result.source.seq))
  // The task the turn answers stays verbatim ahead of the leaf that folded it.
  let assert [task, summary, last_work, last_result] = view
  task |> should.equal(types.User("the task"))
  should.be_true(case summary {
    types.User(text) -> string.contains(text, "the first five steps")
    _ -> False
  })
  list.drop(history, 11) |> should.equal([last_work, last_result])
  runtime.stop(host)
}

pub fn a_later_leaf_is_told_what_earlier_leaves_remember_test() -> Nil {
  let #(host, session) = host(100_000)
  let step = fn(i) {
    let n = int.to_string(i)
    [
      types.Assistant("work " <> n <> " " <> string.repeat("w", 4000)),
      types.ToolOutput(
        "call-" <> n,
        "result " <> n <> string.repeat("r", 4000),
        [],
      ),
    ]
  }
  let first = [types.User("the task"), ..list.flat_map([1, 2, 3], step)]
  save(host, first)
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        request.previous |> should.equal(None)
        Ok("steps one and two")
      },
      first,
    )
  let more = list.flat_map([4, 5, 6], step)
  save(host, more)
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        request.previous |> should.equal(Some("steps one and two"))
        should.be_true(string.contains(
          request.instructions,
          "already remembers",
        ))
        list.each(
          [
            "Task:",
            "Settled:",
            "Contracts:",
            "Changes:",
            "Next actions:",
            "Open:",
          ],
          fn(section) {
            should.be_true(string.contains(request.instructions, section))
          },
        )
        should.be_false(mentions(request, "work 1 "))
        Ok("steps three to five")
      },
      list.append(first, more),
    )
  let assert Ok(view) =
    compact(host, session, fn(_) { Ok("unused") }, list.append(first, more))
  list.filter(view, fn(input) { input == types.User("the task") })
  |> list.length
  |> should.equal(1)
  let assert Ok([one, two]) =
    graph.frontier(lcm_storage(runtime.ledger(host)), "lcm-test")
  #(one.summary, two.summary)
  |> should.equal(#("steps one and two", "steps three to five"))
  runtime.stop(host)
}

/// Folds another strategy stored over the first two user turns, the way
/// snapcompact's archive covers everything before its cut.
fn archive() -> extension.Extension {
  extension.Extension(
    "archive",
    "stand-in for another strategy's stored folds",
    [],
    [
      extension.FoldPlugin(
        compaction.ScopedFolds("archive", ["archive"], fn(_, _, _, history) {
          let inputs = compaction.row_inputs(history)
          let assert Ok(#(evicted, _)) =
            compaction.resume(inputs, compaction.cut_of(list.take(inputs, 4)))
          let #(_, rest) = list.split(history, list.length(evicted))
          Ok(compaction.Prior(
            [row.wrote(types.User("[archive pages]"))],
            rest,
            Some(list.length(evicted)),
          ))
        }),
      ),
    ],
    fn(_) { Ok(Nil) },
    tables: [],
    uses: [],
  )
}

pub fn switching_to_lcm_points_at_the_archive_and_folds_the_live_rows_into_one_leaf_test() -> Nil {
  // The newest turn alone outweighs the 1% tail of a window grown by the
  // python tool's text, so the tail is that turn and nothing before it.
  let #(host, session) = host_with(2000 + python_pinned(), [archive()])
  let ledger = runtime.ledger(host)
  let history = [
    types.User("old one"),
    types.Assistant("old answer one"),
    types.User("old two"),
    types.Assistant("old answer two"),
    types.User("live one"),
    types.Assistant("live answer one"),
    types.User("live two"),
    types.Assistant("live answer two"),
    types.User("tail " <> string.repeat("t", 400)),
  ]
  save(host, history)

  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        case mentions(request, "old"), mentions(request, "live two") {
          False, True -> Ok("the live window, summarized once")
          _, _ -> panic as "only the live rows are summarized, in one request"
        }
      },
      history,
    )
  let assert Ok([s1, _, _, s4, s5, _, _, s8, _]) =
    conversation.load_sources(ledger, "lcm-test")
  let assert Ok([pointer, live]) =
    graph.frontier(lcm_storage(ledger), "lcm-test")
  #(pointer.first_seq, pointer.last_seq)
  |> should.equal(#(s1.source.seq, s4.source.seq))
  pointer.summary
  |> string.starts_with("Earlier history, archived")
  |> should.be_true
  #(live.first_seq, live.last_seq)
  |> should.equal(#(s5.source.seq, s8.source.seq))
  live.summary |> should.equal("the live window, summarized once")
  runtime.stop(host)
}

/// Another strategy's folds whose rest the transcript cannot be matched to:
/// its first message was rewritten after the cut.
fn mismatched_archive() -> extension.Extension {
  extension.Extension(
    "archive",
    "stand-in whose cut the transcript cannot place",
    [],
    [
      extension.FoldPlugin(
        compaction.ScopedFolds("archive", ["archive"], fn(_, _, _, history) {
          let inputs = compaction.row_inputs(history)
          let assert Ok(#(evicted, [_, ..])) =
            compaction.resume(inputs, compaction.cut_of(list.take(inputs, 4)))
          let #(_, rest) = list.split(history, list.length(evicted))
          let rest = case rest {
            [_, ..tail] -> [row.wrote(types.User("rewritten")), ..tail]
            [] -> []
          }
          Ok(compaction.Prior(
            [row.wrote(types.User("[archive pages]"))],
            rest,
            None,
          ))
        }),
      ),
    ],
    fn(_) { Ok(Nil) },
    tables: [],
    uses: [],
  )
}

pub fn an_unplaceable_cut_folds_from_the_first_row_instead_of_failing_test() -> Nil {
  let #(host, session) = host_with(2000, [mismatched_archive()])
  let history = [
    types.User("old one"),
    types.Assistant("old answer one"),
    types.User("old two"),
    types.Assistant("old answer two"),
    types.User("live one"),
    types.Assistant("live answer one"),
    types.User("tail"),
  ]
  save(host, history)
  let assert Ok(_) =
    compact(
      host,
      session,
      fn(request) {
        should.be_true(mentions(request, "old one"))
        Ok("everything before the tail")
      },
      history,
    )
  let assert Ok([leaf]) =
    graph.frontier(lcm_storage(runtime.ledger(host)), "lcm-test")
  leaf.summary |> should.equal("everything before the tail")
  runtime.stop(host)
}

pub fn the_tail_is_the_uncovered_rows_as_the_provider_reads_them_test() -> Nil {
  let #(host, session) = host(100_000)
  let history = [
    types.User("the task"),
    types.Assistant("first look " <> string.repeat("w", 30_000)),
    types.User("next ask"),
    types.Assistant("second look"),
  ]
  save(host, history)
  let assert Ok(_) = compact(host, session, fn(_) { Ok("folded") }, history)
  // A conversion that is not one input per row, as a protocol switch makes.
  let project = fn(rows: List(transcript.SourcedEntry)) {
    Ok(
      list.flat_map(rows, fn(row) {
        case row.entry.input {
          types.Assistant(text) -> {
            let assert Ok([item]) =
              row.history([
                transcript.Entry(..row.entry, source: Some(row.source)),
              ])
            [row.rewrite(item, types.Assistant("converted " <> text))]
          }
          input -> compaction.unsourced([input, input])
        }
      }),
    )
  }
  let converted = [
    transcript.Entry(
      types.User("the task"),
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", 1)),
      None,
      True,
    ),
    transcript.Entry(
      types.Assistant("converted first look " <> string.repeat("w", 30_000)),
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", 2)),
      None,
      True,
    ),
    transcript.Entry(
      types.User("next ask"),
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", 3)),
      None,
      True,
    ),
    transcript.Entry(
      types.User("next ask"),
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", 3)),
      None,
      True,
    ),
    transcript.Entry(
      types.Assistant("converted second look"),
      None,
      None,
      None,
      Some(transcript.SourceRef("lcm-test", 4)),
      None,
      True,
    ),
  ]
  let assert Ok(prepared) =
    runtime.prepare_view_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      None,
      "",
      fn(_) { panic as "no compaction is due" },
      converted,
      False,
      fn(_) { Nil },
      project,
      fn() { False },
      None,
      compaction.prepare,
    )
  let assert [_, ..tail] = compaction.row_inputs(prepared.rows)
  tail
  |> should.equal([
    types.User("next ask"),
    types.User("next ask"),
    types.Assistant("converted second look"),
  ])
  runtime.stop(host)
}

/// A host whose verbatim tail takes `tail` percent of a `capacity` window.
fn tight(capacity: Int, tail: Int) -> #(runtime.Runtime, runtime.Session) {
  let _ = route()
  let installed = [
    memory.extension(),
    lcm_extension.configured_extension(lcm.Config(
      Some(capacity + python_pinned()),
      Some(75),
      tail,
    )),
  ]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, ["lcm-memory", "coding-lcm"]),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "lcm-test",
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
      ),
    )
  let assert Ok(session) = runtime.open_session(host, "lcm-test", "/tmp")
  #(host, session)
}

fn prepare_reported(
  host: runtime.Runtime,
  session: runtime.Session,
  history: List(types.Input),
  reported: Int,
) -> Result(compaction.Prepared, String) {
  runtime.prepare_view_scoped(
    host,
    runtime.prepared(session),
    "model",
    "model",
    None,
    "",
    fn(_) { Ok(compaction.Summary("folded", False, None)) },
    entries(history),
    False,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    Some(reported_sizing(reported)),
    compaction.prepare,
  )
}

pub fn a_window_too_small_to_make_room_is_reported_not_folded_test() -> Nil {
  let #(host, session) = tight(1000, 40)
  // Over the trigger, but all a fold could take is the opening message: the
  // newest step alone outweighs the tail, 40% of the whole window.
  let history = [
    types.User("the task"),
    types.Assistant("look " <> string.repeat("w", 3000)),
    types.ToolOutput("call-1", string.repeat("r", 3000), []),
  ]
  save(host, history)
  let assert Ok(prepared) =
    prepare_reported(host, session, history, 800 + python_pinned())
  prepared.compacted |> should.be_false
  let assert Some(observation) = prepared.observation
  observation.status |> should.equal("window_too_small")
  should.be_true(string.contains(observation.source, lcm.window_too_small))
  // At the window itself there is nothing left but to fold, which here
  // cannot fit either; it is attempted rather than sent as it is.
  let assert Error(reason) =
    prepare_reported(host, session, history, 1000 + python_pinned())
  should.be_true(string.contains(reason, "do not fit the context window"))
  runtime.stop(host)
}

pub fn a_fold_that_can_make_room_still_runs_test() -> Nil {
  let #(host, session) = tight(1000, 20)
  let history = [
    types.User("the task"),
    ..list.flat_map([1, 2, 3, 4], fn(i) {
      let n = int.to_string(i)
      [
        types.Assistant("look " <> n),
        types.ToolOutput("call-" <> n, string.repeat("r", 1200), []),
      ]
    })
  ]
  save(host, history)
  let assert Ok(prepared) =
    prepare_reported(host, session, history, 800 + python_pinned())
  prepared.compacted |> should.be_true
  runtime.stop(host)
}

/// Sizing the pinned prompt alone is a provider count on a reported route, so
/// a request over its trigger asks it once: when the fold checks the prompt
/// can fit at all, not again while projecting the request around it.
pub fn only_the_fold_sizes_the_prompt_alone_test() -> Nil {
  let #(host, session) = tight(1000, 20)
  let history = [
    types.User("the task"),
    ..list.flat_map([1, 2, 3, 4], fn(i) {
      let n = int.to_string(i)
      [
        types.Assistant("look " <> n),
        types.ToolOutput("call-" <> n, string.repeat("r", 1200), []),
      ]
    })
  ]
  save(host, history)
  let asked = process.new_subject()
  let sizing = reported_sizing(800 + python_pinned())
  let counted =
    compaction.Sizing(..sizing, request: fn(inputs) {
      case inputs {
        [] -> process.send(asked, Nil)
        _ -> Nil
      }
      sizing.request(inputs)
    })
  let assert Ok(prepared) =
    runtime.prepare_view_scoped(
      host,
      runtime.prepared(session),
      "model",
      "model",
      None,
      "",
      fn(_) { Ok(compaction.Summary("folded", False, None)) },
      entries(history),
      False,
      fn(_) { Nil },
      compaction.unprojected,
      fn() { False },
      Some(counted),
      compaction.prepare,
    )
  prepared.compacted |> should.be_true
  drain(asked, 0) |> should.equal(1)
  runtime.stop(host)
}

fn drain(subject: process.Subject(Nil), count: Int) -> Int {
  case process.receive(subject, 0) {
    Ok(Nil) -> drain(subject, count + 1)
    Error(Nil) -> count
  }
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}

/// What the python tool, which every session has, adds to the pinned prompt.
/// The windows above were sized for the extensions' own text, so they grow by
/// this much.
fn python_pinned() -> Int {
  size.estimate_request(
    size.Route("", "model", size.by_bytes),
    python_tool.instructions,
    [python_tool.tool().definition],
    [],
  )
  |> size.tokens
}
