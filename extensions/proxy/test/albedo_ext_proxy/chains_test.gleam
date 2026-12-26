//// Kept responses as the store reads them back. The defects: a response
//// unused for 7 days read back, or its last use refreshed, because no save
//// has deleted it yet; and a chain read whole across an expired response.

import albedo_ext_proxy/chains
import albedo_ext_proxy/generated/sql/chains_sql
import albedo_sdk/core_tables
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import sqlight

const day = 86_400

const start = 1_800_000_000

pub fn a_response_unused_for_7_days_is_not_found_test() -> Nil {
  let db = open()
  let assert Ok(Nil) = chains.save(db, response("resp_old", None), start)
  // Every continuation reads this way, whether or not it stores its reply.
  assert chains.chain(db, "resp_old", start + 8 * day)
    == Error(chains.NotFound("resp_old"))
  assert last_used(db, "resp_old") == Some(start)
  // Within the 7 days the same read continues it and marks it used.
  let assert Ok(Nil) = chains.save(db, response("resp_new", None), start)
  let assert Ok([kept]) = chains.chain(db, "resp_new", start + 6 * day)
  assert kept.id == "resp_new"
  assert last_used(db, "resp_new") == Some(start + 6 * day)
}

pub fn an_expired_response_inside_a_chain_ends_it_test() -> Nil {
  let db = open()
  // Saves late enough that none of them deletes the old middle response.
  let assert Ok(Nil) =
    chains.save(db, response("resp_b", Some("resp_a")), start)
  let assert Ok(Nil) =
    chains.save(db, response("resp_a", None), start + 6 * day)
  let assert Ok(Nil) =
    chains.save(db, response("resp_c", Some("resp_b")), start + 6 * day)
  let read = start + 8 * day
  assert chains.chain(db, "resp_c", read) == Error(chains.NotFound("resp_c"))
  assert list.map(["resp_a", "resp_b", "resp_c"], last_used(db, _))
    == [Some(start + 6 * day), Some(start), Some(start + 6 * day)]
}

fn response(id: String, previous: Option(String)) -> chains.Response {
  chains.Response(id, previous, "p", None, "f", None, [], [])
}

fn last_used(db: storage.Storage, id: String) -> Option(Int) {
  let assert Ok(found) =
    storage.query(db, fn(conn) {
      albedo_sqlite.rows(
        "SELECT last_used FROM proxy_responses WHERE id = ?",
        on: conn,
        with: [sqlight.text(id)],
        expecting: decode.field(0, decode.int, decode.success),
      )
    })
  list.first(found) |> option.from_result
}

fn open() -> storage.Storage {
  let assert Ok(ledger) =
    store.start(":memory:", chains_sql.initialise_schema, tables())
  storage.new(ledger, "proxy", chains.tables)
}

fn tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: unused_two,
      importing: unused_two,
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: core_tables.Mail(
      statuses: unused_two,
      queued: unused_two,
      filed: unused_five,
      unfiled_recipients: unused_two,
      file: unused_three,
      requested: unused_two,
      open_counts: unused_two,
    ),
    images: core_tables.Images(payload: unused_two, insert: unused_two),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: unused_four),
  )
}

fn unused_one(_a: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_a: a, _b: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_a: a, _b: b, _c: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_a: a, _b: b, _c: c, _d: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_a: a, _b: b, _c: c, _d: d, _e: e) -> Result(value, String) {
  Error("unused")
}
