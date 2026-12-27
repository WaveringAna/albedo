//// History pages over generated transcripts: paged backwards from a short
//// tail, or forwards from the start, at any page size, they concatenate to
//// the whole history without gaps or repeats. Catches a tail that does not
//// end at the newest entry, a row whose entries are split across pages
//// losing the ones before the split (a thought and its calls share a row),
//// a cursor that skips or repeats at the payload bound, and pages that grow
//// past their limit. Each case runs the route's own projection and
//// continuation tokens over an in-memory store, so no daemon is needed.

import albedo/http/sessions/http_transcript.{type Cursor, Cursor}
import albedo/records/attachments/uploads
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/submission
import albedo/runtime/services/core_store
import albedo/session/work/session_submission
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_model/replay
import albedo_property
import albedo_sdk/history
import albedo_sdk/location
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dynamic/decode
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import mist
import qcheck

const secret = "history-pages-test"

type Row {
  Said(String)
  Answered(String)
  /// A provider item that thinks and makes `calls` calls.
  Thought(calls: Int)
  Result(String)
  /// A row large enough that a few of them reach the page's payload bound.
  Large
}

fn text_generator() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("plain"), [
    qcheck.return("é"),
    // Combining marks and a ZWJ sequence: a grapheme is many scalars.
    qcheck.return("a" <> string.repeat("\u{0301}", 40)),
    qcheck.return("👩\u{200D}💻"),
    qcheck.return(""),
  ])
}

fn row_generator() -> qcheck.Generator(Row) {
  qcheck.from_weighted_generators(#(3, qcheck.map(text_generator(), Said)), [
    #(2, qcheck.map(text_generator(), Answered)),
    #(3, qcheck.map(qcheck.bounded_int(0, 3), Thought)),
    #(2, qcheck.map(text_generator(), Result)),
    #(2, qcheck.return(Large)),
  ])
}

fn input(row: Row, index: Int) -> types.Input {
  let n = int.to_string(index)
  case row {
    Said(text) -> types.User(n <> text)
    Answered(text) -> types.Assistant(n <> text)
    Result(text) -> types.ToolOutput("call-" <> n, n <> text, [])
    Large -> types.User(n <> string.repeat("x", 600_000))
    Thought(calls) -> {
      let assert Ok(item) =
        json.parse(
          json.to_string(replay.message(
            json.string("reply " <> n),
            "thinking " <> n,
            None,
            list.repeat(Nil, calls)
              |> list.index_map(fn(_, call) {
                types.ToolCall(
                  "call-" <> n <> "-" <> int.to_string(call),
                  "python",
                  "{}",
                )
              }),
          )),
          types.replay_decoder(types.ChatCompletions),
        )
      types.Replay(item)
    }
  }
}

type Page {
  Page(ids: List(String), older: Option(String), newer: Option(String))
}

fn page_decoder() -> decode.Decoder(Page) {
  use ids <- decode.field(
    "items",
    decode.list(decode.at(["id"], decode.string)),
  )
  use older <- decode.field("older", decode.optional(decode.string))
  use newer <- decode.field("newer", decode.optional(decode.string))
  decode.success(Page(ids, older, newer))
}

fn read(ledger: store.Store, id: String, limit: Int, cursor: Cursor) -> Page {
  let assert Ok(page) =
    http_transcript.project(secret, ledger, id, "entries", limit, cursor)
  let assert Ok(page) = json.parse(json.to_string(page), page_decoder())
  { list.length(page.ids) <= limit } |> should.be_true
  page
}

fn follow(id: String, limit: Int, token: String) -> Cursor {
  let assert Ok(cursor) =
    http_transcript.cursor_of(secret, id, "entries", limit, token)
  cursor
}

/// Every entry, newest last, read forwards from the start.
fn forwards(
  ledger: store.Store,
  id: String,
  limit: Int,
  upper: Int,
) -> List(String) {
  let first = read(ledger, id, limit, start(upper, "after", 0, limit))
  forwards_from(ledger, id, limit, first, first.ids)
}

fn forwards_from(
  ledger: store.Store,
  id: String,
  limit: Int,
  page: Page,
  seen: List(String),
) -> List(String) {
  case page.newer {
    None -> seen
    Some(token) -> {
      let next = read(ledger, id, limit, follow(id, limit, token))
      forwards_from(ledger, id, limit, next, list.append(seen, next.ids))
    }
  }
}

/// Every entry, newest last, read backwards from a tail of `limit`, which
/// must end at the newest entry.
fn backwards(
  ledger: store.Store,
  id: String,
  limit: Int,
  upper: Int,
) -> List(String) {
  let tail = read(ledger, id, limit, start(upper, "before", upper + 1, limit))
  tail.newer |> should.equal(None)
  backwards_from(ledger, id, limit, tail, tail.ids)
}

fn backwards_from(
  ledger: store.Store,
  id: String,
  limit: Int,
  page: Page,
  seen: List(String),
) -> List(String) {
  case page.older {
    None -> seen
    Some(token) -> {
      let next = read(ledger, id, limit, follow(id, limit, token))
      backwards_from(ledger, id, limit, next, list.append(next.ids, seen))
    }
  }
}

fn start(upper: Int, direction: String, position: Int, limit: Int) -> Cursor {
  Cursor(upper, 0, direction, position, 0, 0, False, limit, 0)
}

fn info(id: String) -> conversation.Info {
  session_info.Info(
    id,
    "new session",
    "/tmp",
    "provider",
    "model",
    types.ChatCompletions,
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

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn pages_cover_the_history_once_in_either_direction_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let cases =
    qcheck.tuple2(
      qcheck.generic_list(row_generator(), qcheck.bounded_int(0, 16)),
      qcheck.bounded_int(1, 5),
    )
  use #(rows, limit) <- albedo_property.run(60, cases)
  // Cases share one store, each under its own session.
  let id = "pages-" <> int.to_string(int.random(1_000_000_000_000))
  let assert Ok(_) = conversation.create(ledger, info(id))
  let inputs = list.index_map(rows, input)
  case inputs {
    [] -> Nil
    _ -> {
      let assert Ok(_) =
        conversation.commit_from(
          ledger,
          id,
          inputs,
          session_info.Idle,
          Some("provider"),
        )
      Nil
    }
  }
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), id)
  let whole = forwards(ledger, id, 200, snapshot.upper)
  list.unique(whole) |> should.equal(whole)
  { list.length(whole) >= list.length(inputs) } |> should.be_true
  forwards(ledger, id, limit, snapshot.upper) |> should.equal(whole)
  backwards(ledger, id, limit, snapshot.upper) |> should.equal(whole)
}

/// The user pasted the previous note before editing a queued upload.
/// The entry's second file has the old name and size but different bytes.
pub fn attachments_follow_the_committed_edit_test() -> Nil {
  let home = scratch.directory("history-files-")
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info("s"))
  let save = fn(input, text, bytes) {
    let files = [uploads.Upload("x.html", ""), uploads.Upload("x.html", bytes)]
    let assert Ok(checked) = uploads.check(files, location.Local("/tmp"))
    let assert Ok(saved) = uploads.expand(text, checked, home, "s", input)
    saved
  }
  let #(original, _) = save("msg", "", "b2xk")
  let key = "msg-0123456789abcdef0123456789abcdef"
  let #(text, files) = save(key, original, "bmV3")
  let text = string.replace(text, home, "/old/home")
  let edited =
    submission.Submission(
      original,
      text,
      "client",
      submission.Chat,
      [],
      Some("msg"),
      Some("msg"),
      Some(original),
      files,
      None,
    )
  let assert Ok(_) = inbox.post(ledger, "s", "client", edited)
  let assert Ok(_) =
    conversation.commit_operations(
      ledger,
      "s",
      session_submission.inputs([edited]),
      session_info.Model,
      None,
      [],
      session_submission.commits([edited], 0),
      [],
      [],
      "run",
      "/tmp",
      [],
    )
  let read = fn(index, input) {
    let req =
      request.new()
      |> request.set_query([#("input_id", input)])
      |> request.set_body(<<>>)
    http_transcript.attachment(home, Ok(ledger), "s", "1", index, req)
  }
  let answer = read("1", "msg")
  assert answer.status == 200
  let assert mist.Bytes(body) = answer.body
  assert bytes_tree.to_bit_array(body) == <<"new":utf8>>
  assert read("0", "msg").status == 200
  assert read("2", "msg").status == 404
  assert read("-1", "msg").status == 400
  assert read("1", "other").status == 404
  let hash =
    crypto.hash(crypto.Sha256, <<"new":utf8>>) |> bit_array.base16_encode
  let path = home <> "/pastes/s/" <> key <> "-" <> hash <> ".html"
  scratch.write_bytes(path, <<"old":utf8>>)
  assert read("1", "msg").status == 404
  scratch.cleanup(home)
  assert read("0", "msg").status == 404
}

/// Ordinary assistant history omits the redundant default speaker field.
pub fn ordinary_assistant_speaker_is_omitted_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let id = "default-speaker"
  let assert Ok(_) = conversation.create(ledger, info(id))
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      id,
      [input(Answered("answer"), 1)],
      session_info.Idle,
      Some("p"),
    )
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), id)
  let assert Ok(page) =
    http_transcript.project(
      secret,
      ledger,
      id,
      "entries",
      10,
      start(snapshot.upper, "after", 0, 10),
    )
  assert !string.contains(json.to_string(page), "\"field\":\"speaker\"")
}

/// A row with more entries than a page holds (a thought, its calls and its
/// reply) is shown over several backwards pages, and the older page still
/// reaches its earliest entries.
pub fn a_row_longer_than_a_page_pages_back_whole_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let id = "long-row"
  let assert Ok(_) = conversation.create(ledger, info(id))
  let inputs =
    list.index_map([Said("plain"), Thought(2), Result("plain")], input)
  let assert Ok(_) =
    conversation.commit_from(ledger, id, inputs, session_info.Idle, Some("p"))
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), id)
  let whole = forwards(ledger, id, 200, snapshot.upper)
  whole
  |> should.equal(["1", "2-thinking", "2-call-0", "2-call-1", "2", "3"])
  list.each([1, 2, 3], fn(limit) {
    backwards(ledger, id, limit, snapshot.upper) |> should.equal(whole)
    forwards(ledger, id, limit, snapshot.upper) |> should.equal(whole)
  })
}
