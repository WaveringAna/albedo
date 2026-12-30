//// The upgrade that compresses saved transcript rows. A defect here changes
//// what a row says or how large readers think it is, hides an image row from
//// the scans that look for its tag, sends every row back to the text index,
//// reports rewrites that never happened, or loses its place when a start is
//// interrupted.

import albedo/generated/sql/records/storage/transcript/trace_rows_sql
import albedo/records/history/conversation
import albedo/records/storage/migrations/transcript_payloads
import albedo/records/storage/transcript/transcript_text
import albedo/runtime
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/search
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/string
import sqlight

const session = "history"

pub fn saved_rows_shrink_and_read_the_same_test() -> Nil {
  let #(host, ledger) = fixture()
  let prose = string.repeat("The kettle clicked TWICE, then stopped. ", 60)
  let rows = [
    transcript_codec.pack(types.User("short")),
    transcript_codec.pack(types.User(prose)),
    transcript_codec.pack(types.ToolOutput("call", prose, [])),
    // Text that only mentions a tag is still a row the image scans return.
    transcript_codec.pack(types.User(prose <> "stored_data")),
    transcript_codec.pack(types.UserImage(prose, [picture()])),
    // A row nothing can decode keeps its exact bytes for healing.
    bit_array.concat(list.repeat(<<"not a term ":utf8>>, 100)),
  ]
  list.each(rows, insert(ledger, _))
  transcript_text.drain(ledger, fn() { True })
  let before = observed(ledger)
  let raw_lengths = list.map(rows, bit_array.byte_size)

  assert transcript_payloads.run(ledger) == Ok(3)
  assert saved(ledger)
    |> list.map(fn(row) { row.1 != None })
    == [False, True, True, False, False, True]
  assert list.map(saved(ledger), fn(row) { transcript_codec.stored_row(row.0) })
    == list.map(rows, Ok)
  let assert Ok(sizes) =
    store.reading(ledger, trace_rows_sql.sizes(
      db: _,
      session:,
      after: 0,
      upper: 100,
      limit: 100,
    ))
  assert list.map(sizes, fn(row) { row.bytes }) == raw_lengths
  assert observed(ledger) == before
  assert transcript_payloads.run(ledger) == Ok(0)
  runtime.stop(host)
}

pub fn an_interrupted_run_keeps_its_pages_and_triggers_test() -> Nil {
  let #(host, ledger) = fixture()
  let row = transcript_codec.pack(types.User(string.repeat("again ", 200)))
  insert(ledger, row)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "WITH RECURSIVE n(i) AS (SELECT 2 UNION ALL SELECT i+1 FROM n WHERE i<600)
       INSERT INTO transcript(seq,session,payload,row_class)
       SELECT i,session,payload,row_class FROM n JOIN transcript ON seq=1",
      [],
    )
  transcript_text.drain(ledger, fn() { True })
  let before = observed(ledger)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER stop BEFORE UPDATE OF raw_bytes ON transcript WHEN OLD.seq=600 BEGIN SELECT RAISE(ABORT,'stopped'); END",
      [],
    )
  assert transcript_payloads.run(ledger) == Error("stopped")
  let compressed = fn() { list.count(saved(ledger), fn(row) { row.1 != None }) }
  let kept = compressed()
  assert kept > 0 && kept < 600

  let assert Ok(Nil) = store_fixture.write(ledger, "DROP TRIGGER stop", [])
  assert observed(ledger) == before
  assert transcript_payloads.run(ledger) == Ok(600 - kept)
  assert compressed() == 600
  assert observed(ledger) == before
  runtime.stop(host)
}

/// What compression must leave alone: the table's triggers, the rows waiting
/// for the text index, the recorded rewrites, and what a search finds.
fn observed(
  ledger: store.Store,
) -> #(List(String), List(Int), List(Int), List(#(Int, String))) {
  let assert Ok(triggers) =
    store_fixture.read(
      ledger,
      "SELECT sql FROM sqlite_schema WHERE type='trigger' AND tbl_name='transcript' ORDER BY name",
      [],
      decode.field(0, decode.string, decode.success),
    )
  let numbers = fn(sql) {
    let assert Ok(found) =
      store_fixture.read(
        ledger,
        sql,
        [],
        decode.field(0, decode.int, decode.success),
      )
    found
  }
  // "ck" is too short for the index, so the scan reads the rows themselves.
  let found =
    list.flat_map(["kettle clicked twice", "ck", "again"], fn(needle) {
      let assert Ok(page) =
        search.page(storage.host(ledger), session, needle, 0, 1000, 0, 1000)
      assert page.count == list.length(page.matches)
      list.map(page.matches, fn(match) { #(match.seq, match.text) })
    })
  #(
    triggers,
    numbers("SELECT seq FROM transcript_text_pending ORDER BY seq"),
    numbers("SELECT id FROM transcript_rewrites ORDER BY id"),
    found,
  )
}

fn saved(ledger: store.Store) -> List(#(BitArray, option.Option(Int))) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT payload,raw_bytes FROM transcript ORDER BY seq",
      [],
      {
        use payload <- decode.field(0, decode.bit_array)
        use raw_bytes <- decode.field(1, decode.optional(decode.int))
        decode.success(#(payload, raw_bytes))
      },
    )
  rows
}

fn insert(ledger: store.Store, payload: BitArray) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(session,payload,row_class) VALUES(?,?,'user')",
      [sqlight.text(session), sqlight.blob(payload)],
    )
  Nil
}

fn picture() -> types.Image {
  let assert Ok(image) =
    types.stored_image(
      "image/png",
      string.repeat("ab", 32),
      4,
      fn() { Error(Nil) },
      1,
      1,
      3,
    )
  image
}

fn fixture() -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session,
        "fixture",
        "/tmp",
        "fixture",
        "fixture",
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
  #(host, ledger)
}
