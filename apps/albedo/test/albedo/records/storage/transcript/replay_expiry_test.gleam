//// Encrypted provider state goes from rows older than the retention
//// (`replay_expiry.expire`).
////
//// Defects: a row inside the retention, without a timestamp or changed since
//// it was read losing its state; an old row keeping it because a page, a
//// budget, a wrong clock or a loaded session stood before it; a row's text
//// or its search result going with the state; a sweep with nothing due
//// reading rows again.

import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/records/storage/transcript/replay_expiry
import albedo/records/storage/transcript/transcript_payloads
import albedo/records/storage/transcript/transcript_text
import albedo/runtime
import albedo/support/store_fixture
import albedo/support/stored_rows
import albedo_model as types
import albedo_sdk/compaction
import albedo_sdk/search
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

const now = 2_000_000_000_000

const day = 86_400_000

pub fn only_rows_past_the_retention_lose_their_state_test() -> Nil {
  let #(host, ledger) = fixture(["a", "b"])
  let old = now - replay_expiry.retention_ms
  insert(ledger, "a", Some(old - day), sealed("kettle one", 4000))
  insert(ledger, "a", None, sealed("kettle two", 4000))
  // Written while the clock was wrong.
  insert(ledger, "a", Some(now + 900 * day), sealed("kettle three", 4000))
  insert(ledger, "a", Some(old), sealed("kettle four", 200))
  insert(ledger, "a", Some(old + 1), sealed("kettle five", 4000))
  insert(ledger, "b", Some(old - day), sealed("kettle six", 4000))
  transcript_text.drain(ledger, fn() { True })

  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(3)
  assert kept(ledger, "a") == [False, True, True, False, True]
  assert kept(ledger, "b") == [False]
  let _ = stored_rows.compressed(ledger)

  assert summaries(ledger, "a")
    == [
      "kettle one",
      "kettle two",
      "kettle three",
      "kettle four",
      "kettle five",
    ]
  // Retrieval indexes the visible answer, not private reasoning summaries.
  insert(
    ledger,
    "a",
    Some(now),
    transcript_codec.pack(types.Assistant("a kettle")),
  )
  assert found(ledger, "a") == 1
  transcript_text.drain(ledger, fn() { True })
  assert found(ledger, "a") == 1

  // The row that was too young goes once it is old enough.
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(0)
  assert replay_expiry.expire(ledger, now + 1, none_loaded, always) == Ok(1)
  assert kept(ledger, "a") == [False, True, True, False, False]
  runtime.stop(host)
}

pub fn expiry_detaches_a_shared_body_only_for_the_unloaded_session_test() -> Nil {
  let #(host, ledger) = fixture(["a", "b"])
  let shared = sealed("kettle", 4000)
  let written = Some(now - 30 * day)
  insert(ledger, "a", written, shared)
  insert(ledger, "b", written, shared)
  insert(ledger, "b", written, sealed("saucer", 4000))
  transcript_text.drain(ledger, always)
  let assert Ok(_) = transcript_payloads.run(ledger)
  let references = fn() {
    store_fixture.read(
      ledger,
      "SELECT count(payload_id) FROM transcript",
      [],
      decode.field(0, decode.int, decode.success),
    )
  }
  assert references() == Ok([2])
  assert summaries(ledger, "b") == ["kettle", "saucer"]
  assert replay_expiry.expire(ledger, now, fn(id) { id == "a" }, always)
    == Ok(2)
  assert references() == Ok([1])
  assert kept(ledger, "a") == [True]
  assert kept(ledger, "b") == [False, False]
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(1)
  assert references() == Ok([0])
  assert summaries(ledger, "a") == ["kettle"]
  runtime.stop(host)
}

pub fn a_loaded_session_waits_for_a_later_sweep_test() -> Nil {
  let #(host, ledger) = fixture(["a", "b"])
  insert(ledger, "a", Some(now - 30 * day), sealed("first", 4000))
  insert(ledger, "b", Some(now - 30 * day), sealed("second", 4000))
  let loaded = fn(id) { id == "a" }
  assert replay_expiry.expire(ledger, now, loaded, always) == Ok(1)
  assert kept(ledger, "a") == [True]
  assert kept(ledger, "b") == [False]
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(1)
  assert kept(ledger, "a") == [False]
  runtime.stop(host)
}

/// The writer checks whether the session is loaded after the page was read,
/// so a change made there falls between the read and the write.
pub fn a_row_changed_after_it_was_read_is_kept_test() -> Nil {
  let #(host, ledger) = fixture(["a"])
  insert(ledger, "a", Some(now - 30 * day), sealed("before", 4000))
  let replace = fn(_) {
    // Different bytes at every call.
    let changed = "changed " <> int.to_string(int.random(1_000_000_000))
    let saved = transcript_codec.store(sealed(changed, 5000))
    let assert Ok(Nil) =
      store_fixture.write(
        ledger,
        "UPDATE transcript SET payload=?,raw_bytes=?",
        [
          sqlight.blob(saved.payload),
          sqlight.nullable(sqlight.int, saved.raw_bytes),
        ],
      )
    False
  }
  assert replay_expiry.expire(ledger, now, replace, always) == Ok(0)
  assert kept(ledger, "a") == [True]
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(1)
  assert kept(ledger, "a") == [False]
  runtime.stop(host)
}

pub fn a_backlog_spans_pages_and_sweeps_test() -> Nil {
  let #(host, ledger) = fixture(["a"])
  list.repeat(Nil, 150)
  |> list.index_map(fn(_, index) {
    insert(
      ledger,
      "a",
      Some(now - 30 * day + index),
      sealed("row " <> int.to_string(index), 1000),
    )
  })
  // A sweep without time left reads nothing.
  assert replay_expiry.expire(ledger, now, none_loaded, fn() { False }) == Ok(0)
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(150)
  assert !list.contains(kept(ledger, "a"), True)

  // A row with an old time that arrives later is reached within a retention.
  insert(ledger, "a", Some(now - 20 * day), sealed("late", 1000))
  assert replay_expiry.expire(ledger, now, none_loaded, always) == Ok(0)
  assert replay_expiry.expire(
      ledger,
      now + replay_expiry.retention_ms,
      none_loaded,
      always,
    )
    == Ok(1)
  runtime.stop(host)
}

fn none_loaded(_id: String) -> Bool {
  False
}

fn always() -> Bool {
  True
}

/// A packed reasoning row that shows `summary` and holds `size` characters
/// that do not compress, as encrypted state does not.
fn sealed(summary: String, size: Int) -> BitArray {
  let assert Ok(item) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("reasoning")),
        #("id", json.string("rs_1")),
        #(
          "summary",
          json.array(
            [
              json.object([
                #("type", json.string("summary_text")),
                #("text", json.string(summary)),
              ]),
            ],
            of: fn(v) { v },
          ),
        ),
        #("encrypted_content", json.string(noise(size, 7, ""))),
      ]),
    )
  transcript_codec.pack(types.Replay(item))
}

fn noise(size: Int, seed: Int, made: String) -> String {
  case string.length(made) >= size {
    True -> string.slice(made, 0, size)
    False -> {
      let next = { seed * 48_271 } % 2_147_483_647
      noise(size, next, made <> int.to_base16(next))
    }
  }
}

/// Whether each of the session's rows still holds encrypted state. Every row
/// must still say what it said.
fn kept(ledger: store.Store, session: String) -> List(Bool) {
  let assert Ok(entries) = conversation.load_entries(ledger, session)
  list.filter_map(entries, fn(entry) {
    case entry.input {
      types.Replay(item) -> Ok(types.replay_has(item, "encrypted_content"))
      _ -> Error(Nil)
    }
  })
}

fn summaries(ledger: store.Store, session: String) -> List(String) {
  let assert Ok(entries) = conversation.load_entries(ledger, session)
  list.map(entries, fn(entry) {
    let assert types.Replay(item) = entry.input
    compaction.assistant_thinking(item)
  })
}

fn found(ledger: store.Store, session: String) -> Int {
  let assert Ok(page) =
    search.page(storage.host(ledger), session, "kettle", 0, 1000, 0, 1000)
  page.count
}

fn insert(
  ledger: store.Store,
  session: String,
  timestamp: Option(Int),
  row: BitArray,
) -> Nil {
  let saved = transcript_codec.store(row)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(session,payload,raw_bytes,timestamp,row_class) VALUES(?,?,?,?,'other')",
      [
        sqlight.text(session),
        sqlight.blob(saved.payload),
        sqlight.nullable(sqlight.int, saved.raw_bytes),
        sqlight.nullable(sqlight.int, timestamp),
      ],
    )
  Nil
}

fn fixture(sessions: List(String)) -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  list.each(sessions, fn(id) {
    let assert Ok(_) =
      conversation.create(
        ledger,
        session_info.Info(
          id,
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
    Nil
  })
  #(host, ledger)
}
