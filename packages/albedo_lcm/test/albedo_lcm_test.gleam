//// Unit checks for `albedo_lcm.source_text` (including `Replay` tool calls)
//// and `albedo_lcm/graph`'s single-connection `saved_in` and guarded
//// `forget_session`. Full store-and-transcript integration stays in `apps/albedo`.

import albedo_lcm
import albedo_lcm/generated/sql/graph_sql
import albedo_lcm/graph
import albedo_model as types
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dict
import gleam/dynamic
import gleam/list
import gleam/option.{None, Some}
import gleam/result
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
  let assert Ok(ledger) = store.start(":memory:", fn(_) { Ok(Nil) }, tables)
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

pub fn source_text_preserves_replay_calls_and_handles_null_tool_calls_test() -> Nil {
  assert albedo_lcm.source_text(types.User("hi")) == Ok("[user] hi")
  assert albedo_lcm.source_text(types.Assistant("done"))
    == Ok("[assistant] done")
  assert albedo_lcm.source_text(types.Assistant("")) == Error(Nil)
  assert albedo_lcm.source_text(types.ToolOutput("id1", "out", []))
    == Ok("[tool output id1] out")

  let no_calls =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string("plain answer")),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(no_calls))
    == Ok("[assistant] plain answer")

  let call_item =
    dynamic.properties([
      #(dynamic.string("id"), dynamic.string("call_1")),
      #(dynamic.string("type"), dynamic.string("function")),
      #(
        dynamic.string("function"),
        dynamic.properties([
          #(dynamic.string("name"), dynamic.string("shell")),
          #(dynamic.string("arguments"), dynamic.string("{\"cmd\":\"ls\"}")),
        ]),
      ),
    ])
  let call_only =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("tool_calls"), dynamic.list([call_item])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(call_only))
    == Ok("[assistant]\n[call shell]\ncmd: ls")

  let text_and_call =
    types.replay_item(
      types.ChatCompletions,
      dynamic.properties([
        #(dynamic.string("role"), dynamic.string("assistant")),
        #(dynamic.string("content"), dynamic.string("Running check")),
        #(dynamic.string("tool_calls"), dynamic.list([call_item])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(text_and_call))
    == Ok("[assistant] Running check\n\n[call shell]\ncmd: ls")

  let responses_call =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("function_call")),
        #(dynamic.string("call_id"), dynamic.string("fc_1")),
        #(dynamic.string("name"), dynamic.string("read")),
        #(
          dynamic.string("arguments"),
          dynamic.string("{\"path\":\"README.md\"}"),
        ),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(responses_call))
    == Ok("[assistant]\n[call read]\npath: README.md")

  let encrypted_only =
    types.replay_item(
      types.Responses,
      dynamic.properties([
        #(dynamic.string("type"), dynamic.string("reasoning")),
        #(dynamic.string("encrypted_content"), dynamic.string("SECRET")),
        #(dynamic.string("summary"), dynamic.list([])),
      ]),
    )
  assert albedo_lcm.source_text(types.Replay(encrypted_only)) == Error(Nil)
}

pub fn graph_forget_session_and_saved_in_test() -> Nil {
  let ledger = stub_store()
  let caller = storage.new(ledger, "lcm-memory", graph.tables)
  let ungranted = storage.new(ledger, "other", [])

  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      assert graph.forget_session(db, "missing") == Ok(Nil)
      assert graph.saved_in(caller, db, "s1") == Ok(#(False, 0, []))
      assert case graph.saved_in(ungranted, db, "s1") {
        Error(_) -> True
        Ok(_) -> False
      }
      Ok(Nil)
    })

  let assert Ok(Nil) = graph.initialise(caller)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      let assert Ok(Nil) =
        graph_sql.insert_state(db:, session: Some("s1"), last_seq: 7)
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "s1",
          depth: 0,
          first_seq: 1,
          last_seq: 7,
          summary: "leaf one",
          cut_off: 0,
          written_by: None,
          voice: "spec",
        )
      let assert Ok(Nil) =
        graph_sql.insert_state(db:, session: Some("s2"), last_seq: 3)
      let assert Ok(#(True, 7, [node])) = graph.saved_in(caller, db, "s1")
      assert node.summary == "leaf one"
      assert node.first_seq == 1
      assert node.last_seq == 7
      assert graph.forget_session(db, "s1") == Ok(Nil)
      assert graph.saved_in(caller, db, "s1") == Ok(#(True, 0, []))
      assert graph.saved_in(caller, db, "s2") == Ok(#(True, 3, []))
      Ok(Nil)
    })
  assert store.close(ledger) == Ok(Nil)

  let assert Ok(bare) = sqlight.open(":memory:")
  assert graph.forget_session(bare, "s1") == Ok(Nil)
  let _ = albedo_sqlite.close(bare)
  Nil
}

pub fn repair_row_references_moves_foreign_starts_once_and_preserves_bounds_test() -> Nil {
  let ledger = stub_store()
  let caller = storage.new(ledger, "lcm-memory", graph.tables)
  // A non-owner extension is refused even when granted graph.owner().
  let feature_caller =
    storage.new(ledger, "persistent-agent", [])
    |> storage.grant([graph.owner()])
  // Missing tables report 0 without error.
  let lookup = fn(_db, session, seq) {
    let owned =
      dict.from_list([
        #("mine", [10, 11, 14, 15]),
        #("other", [1, 12, 13]),
      ])
    let seqs = dict.get(owned, session) |> result.unwrap([])
    Ok(list.find(seqs, fn(row) { row >= seq }) |> option.from_result)
  }
  assert case graph.repair_row_references(feature_caller, lookup) {
    Error(_) -> True
    Ok(_) -> False
  }
  assert graph.repair_row_references(caller, lookup) == Ok(0)

  let assert Ok(Nil) = graph.initialise(caller)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "mine",
          depth: 0,
          first_seq: 10,
          last_seq: 11,
          summary: "already-own",
          cut_off: 0,
          written_by: None,
          voice: "memory",
        )
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "mine",
          depth: 0,
          first_seq: 12,
          last_seq: 14,
          summary: "foreign-leaf",
          cut_off: 0,
          written_by: None,
          voice: "memory",
        )
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "mine",
          depth: 1,
          first_seq: 12,
          last_seq: 15,
          summary: "foreign-parent",
          cut_off: 0,
          written_by: None,
          voice: "memory",
        )
      // No later own row at all: stays put.
      let assert Ok(_) =
        graph_sql.insert_node(
          db:,
          session: "mine",
          depth: 0,
          first_seq: 16,
          last_seq: 16,
          summary: "past-end",
          cut_off: 0,
          written_by: None,
          voice: "memory",
        )
      // Next own row (14) exceeds last_seq (13): stays put so last_seq >= first_seq holds.
      let assert Ok(Nil) =
        graph_sql.insert_pending(
          db:,
          session: "mine",
          first_seq: 12,
          last_seq: 13,
          summary: "unbounded-foreign",
          cut_off: 0,
          written_by: None,
        )
      // First memory of a non-first session started at 1: moves to 10.
      let assert Ok(Nil) =
        graph_sql.insert_pending(
          db:,
          session: "mine",
          first_seq: 1,
          last_seq: 11,
          summary: "started-at-one",
          cut_off: 0,
          written_by: None,
        )
      let assert Ok(Nil) =
        graph_sql.insert_pending(
          db:,
          session: "mine",
          first_seq: 12,
          last_seq: 15,
          summary: "foreign-pending",
          cut_off: 0,
          written_by: None,
        )
      let assert Ok(Nil) =
        graph_sql.insert_pending(
          db:,
          session: "mine",
          first_seq: 14,
          last_seq: 15,
          summary: "own-pending",
          cut_off: 0,
          written_by: None,
        )
      Ok(Nil)
    })

  // 2 nodes (12->14) + 2 pending (1->10, 12->14) = 4 repaired; past-end and unbounded-foreign stay put.
  assert graph.repair_row_references(caller, lookup) == Ok(4)
  assert graph.repair_row_references(caller, lookup) == Ok(0)

  let assert Ok(nodes) =
    store.query(ledger, graph_sql.list_nodes(
      _,
      session: "mine",
      page_limit: 20,
      page_offset: 0,
    ))
  assert list.map(nodes, fn(row) { #(row.summary, row.first_seq, row.last_seq) })
    == [
      #("already-own", 10, 11),
      #("foreign-leaf", 14, 14),
      #("foreign-parent", 14, 15),
      #("past-end", 16, 16),
    ]
  let assert Ok(pending) = graph.pending(caller, "mine")
  assert list.map(pending, fn(row) {
      #(row.summary, row.first_seq, row.last_seq)
    })
    == [
      #("started-at-one", 10, 11),
      #("unbounded-foreign", 12, 13),
      #("foreign-pending", 14, 15),
      #("own-pending", 14, 15),
    ]
  assert store.close(ledger) == Ok(Nil)
  Nil
}
