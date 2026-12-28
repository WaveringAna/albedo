//// Stores an older release left behind, read by current code. The store in
//// test/fixtures/reference-store was written by the reference daemon
//// (test/manual/record_reference_store.py): one session, a turn that ran
//// Python and a turn that answered, reporting 100 + 20, 100 + 20 and
//// 300 + 40 tokens, and a title call that failed; and a second session whose
//// title call failed too. Each test takes it back
//// to the shape a release before a feature left, as that feature's upgrade
//// found it, and checks what the upgrade promises. Catches totals that start
//// empty instead of from the history, a trigger not installed after the
//// backfill, and rows from before stamping that gain a time and change the
//// prefix a provider cached.

import albedo/kernel/execution/result_view
import albedo/records/history/conversation
import albedo/records/storage/migrations/usage_hours as usage_hours_migration
import albedo/records/storage/requests
import albedo/records/storage/stream_trace
import albedo/records/usage/usage_hours
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_file
import albedo_model as types
import albedo_sdk/request_history
import albedo_sdk/session_info
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sqlite
import albedo_wire/usage as wire
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should

const fixture = "test/fixtures/reference-store/albedo.sqlite"

const session = "01a1fbbf-dd2f-7f01-8a27-59c8c67b26fe"

/// A private copy of the reference store, opened after `older` takes it
/// back to an earlier release's shape.
fn reference_store(older: String) -> #(store.Store, String) {
  let path = scratch.database()
  let assert Ok(bytes) = albedo_file.read(fixture)
  let assert Ok(Nil) = albedo_file.write_private(path, bytes)
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  let assert Ok(Nil) =
    store.query(ledger, fn(db) { albedo_sqlite.exec(older, on: db) })
  #(ledger, path)
}

fn turn_total(ledger: store.Store) -> wire.UsageLine {
  let assert Ok(last) =
    store.query(ledger, fn(db) {
      store_fixture.one(
        db,
        "SELECT MAX(finished_ms) FROM provider_requests",
        [],
        decode_int(),
        "no requests",
      )
    })
  let assert Ok(summary) =
    usage_hours.summary(ledger, last, 1, 0, usage_hours.AllScopes)
  let assert [line] = summary.lines
  line
}

fn decode_int() -> decode.Decoder(Int) {
  decode.field(0, decode.int, decode.success)
}

/// The totals a release before them never kept are backfilled from the
/// calls it recorded, once, and the calls after the upgrade count on.
pub fn a_store_from_before_the_totals_is_backfilled_and_counts_on_test() -> Nil {
  let #(ledger, path) =
    reference_store(
      "DROP TRIGGER provider_requests_usage; DROP TABLE usage_hours;",
    )
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) = usage_hours_migration.run(ledger)
  let total = turn_total(ledger)
  #(total.calls, total.errors, total.input_tokens, total.output_tokens)
  |> should.equal(#(5, 2, 500, 80))
  // Running the upgrade again counts nothing twice.
  let assert Ok(Nil) = usage_hours_migration.run(ledger)
  turn_total(ledger) |> should.equal(total)

  // As the fixture's own calls went, just after them.
  let assert Ok([#(provider, last)]) =
    store_fixture.read(
      ledger,
      "SELECT provider,MAX(finished_ms) FROM provider_requests",
      [],
      {
        use provider <- decode.field(0, decode.string)
        use last <- decode.field(1, decode.int)
        decode.success(#(provider, last))
      },
    )
  let assert Ok(_) =
    requests.record(
      ledger,
      requests.Call(
        session,
        requests.Turn,
        "fixture",
        provider,
        Some("fixture"),
        "fixture-model",
        None,
        last + 1,
        last + 2,
        requests.Completed,
        Some(types.Usage(7, 3, None, None, None, None, None)),
        request_history.Prefix("head", 1, Some(0), None, None),
        [],
        "after-upgrade",
        "",
        stream_trace.Streamed(None, 0, 0, 0),
        stream_trace.unreported,
        None,
        None,
        None,
      ),
    )
  let after = turn_total(ledger)
  #(after.calls, after.input_tokens, after.output_tokens)
  |> should.equal(#(6, 507, 83))
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

/// Rows from before stamping reach the model as they always did, without a
/// time, so the prefix a provider cached still matches; rows written after
/// the upgrade carry their time.
pub fn rows_from_before_stamping_keep_their_prefix_test() -> Nil {
  let #(ledger, path) = reference_store("UPDATE transcript SET stamped=0;")
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(entries) = conversation.load_entries(ledger, session)
  let cells =
    result_view.cell_calls(list.map(entries, fn(entry) { entry.input }))
  let sent =
    list.map(entries, fn(entry) {
      result_view.request_entry(
        entry.input,
        transcript.model_timestamp(entry),
        cells,
      )
    })
  sent
  |> list.map(texts)
  |> list.flatten
  |> list.filter(fn(text) {
    string.starts_with(text, "[") || string.contains(text, "\"at\"")
  })
  |> should.equal([])
  list.contains(sent, types.User("first question")) |> should.be_true

  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      [types.User("after the upgrade")],
      session_info.Idle,
      Some("responses"),
    )
  let assert Ok(entries) = conversation.load_entries(ledger, session)
  let assert Ok(newest) = list.last(entries)
  let assert types.User(text) =
    result_view.request_entry(
      newest.input,
      transcript.model_timestamp(newest),
      cells,
    )
  {
    string.starts_with(text, "[")
    && string.ends_with(text, "]\nafter the upgrade")
  }
  |> should.be_true
  assert store.close(ledger) == Ok(Nil)
  scratch.remove_database(path)
}

fn texts(input: types.Input) -> List(String) {
  case input {
    types.User(text) | types.Assistant(text) -> [text]
    types.UserImage(text, _) -> [text]
    types.ToolOutput(_, output, _) -> [output]
    types.Replay(_) -> []
  }
}
