//// The text index may only narrow a search: every session with a row whose
//// text holds the needle stays a candidate however rows are written,
//// rewritten, indexed, or removed. Once every row is indexed it narrows
//// exactly to the sessions whose rows hold each of the needle's trigrams.
//// The model is a linear scan of the rows the test wrote; interleavings of
//// writes and bounded index turns are what a scripted case misses.

import albedo/history/conversation
import albedo/runtime
import albedo/storage/transcript_text
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/search
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set
import gleam/string
import gleeunit/should
import qcheck.{type Generator}
import sqlight

type Op {
  Insert(session: String, text: String)
  Update(pick: Int, text: String)
  Delete(pick: Int)
  Index(rows: Int, bytes: Int)
  Drain
  Query(needle: String)
}

pub fn the_index_never_loses_a_match_model_test() -> Nil {
  let #(host, ledger) = fixture()
  let assert Ok(_) = transcript_text.install(ledger)
  // One store serves every case: each case starts from no rows.
  use ops <- albedo_property.run(
    80,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 30)),
  )
  let assert Ok(_) = store_fixture.write(ledger, "DELETE FROM transcript", [])
  let rows =
    list.fold(ops, dict.new(), fn(rows, op) {
      let rows = apply(ledger, rows, op)
      case op {
        Query(needle) -> check(ledger, rows, needle, False)
        _ -> Nil
      }
      rows
    })
  transcript_text.drain(ledger, fn() { True })
  list.each(needles(rows), fn(needle) { check(ledger, rows, needle, True) })
  let _ = host
  Nil
}

/// Rows by seq: session and text.
fn apply(
  ledger: store.Store,
  rows: Dict(Int, #(String, String)),
  op: Op,
) -> Dict(Int, #(String, String)) {
  let seqs = dict.keys(rows) |> list.sort(int.compare)
  case op {
    Insert(session:, text:) -> {
      // A seq freed by a delete, or by the previous case, is used again.
      let seq = list.fold(seqs, 0, int.max) + 1
      insert(ledger, session, seq, text)
      dict.insert(rows, seq, #(session, text))
    }
    Update(pick:, text:) ->
      case pick_from(seqs, pick) {
        Error(Nil) -> rows
        Ok(seq) -> {
          let assert Ok(_) =
            store_fixture.write(
              ledger,
              "UPDATE transcript SET payload=? WHERE seq=?",
              [
                sqlight.blob(transcript_codec.pack(types.User(text))),
                sqlight.int(seq),
              ],
            )
          let assert Ok(#(session, _)) = dict.get(rows, seq)
          dict.insert(rows, seq, #(session, text))
        }
      }
    Delete(pick:) ->
      case pick_from(seqs, pick) {
        Error(Nil) -> rows
        Ok(seq) -> {
          let assert Ok(_) =
            store_fixture.write(ledger, "DELETE FROM transcript WHERE seq=?", [
              sqlight.int(seq),
            ])
          dict.delete(rows, seq)
        }
      }
    Index(rows: count, bytes:) -> {
      let assert Ok(_) = transcript_text.index(ledger, count, bytes)
      rows
    }
    Drain -> {
      transcript_text.drain(ledger, fn() { True })
      rows
    }
    Query(_) -> rows
  }
}

/// Every session with a row holding `needle` is a candidate. When every row
/// is indexed, the candidates are exactly the sessions with a row holding
/// each of its trigrams.
fn check(
  ledger: store.Store,
  rows: Dict(Int, #(String, String)),
  needle: String,
  indexed: Bool,
) -> Nil {
  let needle = string.lowercase(needle)
  let holding = fn(test_text: fn(String) -> Bool) {
    dict.values(rows)
    |> list.filter(fn(row) { test_text(string.lowercase(row.1)) })
    |> list.map(fn(row) { row.0 })
    |> list.unique
    |> list.sort(string.compare)
  }
  let matching = holding(string.contains(_, needle))
  case candidates(ledger, needle), model_trigrams(needle) {
    None, [] -> Nil
    Some(found), [_, ..] as trigrams -> {
      assert list.all(matching, list.contains(found, _))
      case indexed {
        True -> {
          assert found
            == holding(fn(text) { list.all(trigrams, string.contains(text, _)) })
          Nil
        }
        False -> Nil
      }
    }
    _, _ -> panic as "a needle of three or more code points was not looked up"
  }
}

fn model_trigrams(needle: String) -> List(String) {
  let points = string.to_graphemes(needle)
  list.window(points, 3) |> list.map(string.concat)
}

/// Needles drawn from the rows' own texts, so most of them match.
fn needles(rows: Dict(Int, #(String, String))) -> List(String) {
  dict.values(rows)
  |> list.flat_map(fn(row) {
    let text = row.1
    let length = string.length(text)
    [string.slice(text, 0, 3), string.slice(text, length / 2, 4), text]
  })
  |> list.filter(fn(needle) { string.trim(needle) == needle && needle != "" })
}

fn pick_from(seqs: List(Int), pick: Int) -> Result(Int, Nil) {
  case seqs {
    [] -> Error(Nil)
    _ -> list.drop(seqs, pick % list.length(seqs)) |> list.first
  }
}

fn op() -> Generator(Op) {
  let text =
    qcheck.generic_string(
      qcheck.codepoint_from_strings("a", ["b", "A", "ü", "Ü", "ï", "🐈", "-"]),
      qcheck.bounded_int(0, 8),
    )
  let session =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b"),
      qcheck.return("c"),
    ])
  qcheck.from_weighted_generators(#(4, qcheck.map2(session, text, Insert)), [
    #(2, qcheck.map2(qcheck.bounded_int(0, 9), text, Update)),
    #(1, qcheck.map(qcheck.bounded_int(0, 9), Delete)),
    #(
      2,
      qcheck.map2(qcheck.bounded_int(1, 3), qcheck.bounded_int(1, 120), Index),
    ),
    #(1, qcheck.return(Drain)),
    #(
      3,
      qcheck.map(
        qcheck.generic_string(
          qcheck.codepoint_from_strings("a", ["b", "A", "ü", "Ü", "🐈"]),
          qcheck.bounded_int(1, 4),
        ),
        Query,
      ),
    ),
  ])
}

pub fn rows_rank_by_the_rare_words_they_hold_test() -> Nil {
  let #(host, ledger) = fixture()
  let assert Ok(_) = transcript_text.install(ledger)
  insert(ledger, "a", 1, "the lamp is on and the kettle clicked")
  insert(ledger, "a", 2, "the lamp is on")
  insert(ledger, "a", 3, "the lamp is on again")
  insert(ledger, "a", 4, "only the KETTLE")
  insert(ledger, "b", 5, "the lamp and the kettle, somewhere else")
  transcript_text.drain(ledger, fn() { True })
  search.ranked(storage.host(ledger), "a", ["kettle", "lamp", "is"], 3)
  |> should.equal(Ok([1, 4, 3]))
  let _ = host
  Nil
}

/// A row's best passage comes back alone, at its own line, and the least
/// relevant ones go first when the room runs out.
pub fn the_best_passages_come_back_at_their_lines_test() -> Nil {
  let #(host, ledger) = fixture()
  let assert Ok(_) = transcript_text.install(ledger)
  let filler = string.repeat("nothing of note happened here\n", 40)
  insert(ledger, "a", 1, filler <> "the kettle clicked twice")
  insert(ledger, "a", 2, "a kettle\n" <> filler)
  insert(ledger, "b", 3, "the kettle clicked, somewhere else")
  transcript_text.drain(ledger, fn() { True })
  let picked = fn(bytes) {
    let assert Ok(rows) =
      search.passages(
        storage.host(ledger),
        "a",
        ["kettle", "click", "twice"],
        [],
        bytes,
      )
    rows
  }
  let assert [search.Picked(1, 42, [clicked])] = picked(1000)
  assert list.last(clicked.lines) == Ok("the kettle clicked twice")
  // The rendered row has a `[user]` line above its text.
  assert clicked.line + list.length(clicked.lines) == 42
  let assert [search.Picked(1, _, _), search.Picked(2, _, [opening])] =
    picked(10_000)
  assert opening.line == 0
  let _ = host
  Nil
}

pub fn the_index_narrows_a_search_without_losing_a_match_test() -> Nil {
  let #(host, ledger) = fixture()
  insert(ledger, "a", 1, "pushed to GIT.KLBR.NET just now")
  insert(ledger, "b", 2, "nothing to see")
  let assert Ok(_) = transcript_text.install(ledger)
  // Rows from before the index wait for it, so every session stays a
  // candidate.
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a"]))
  candidates(ledger, "never said") |> should.equal(Some([]))
  // A needle shorter than a trigram cannot be looked up.
  candidates(ledger, "<3") |> should.equal(None)

  // Rows written later wait until they are indexed. A turn over its byte
  // budget still indexes its newest row, and leaves the rest waiting.
  insert(ledger, "b", 3, "an older git.klbr.net mention")
  insert(ledger, "c", 5, "Café ÜNÏCODE")
  candidates(ledger, "ünï") |> should.equal(Some(["b", "c"]))
  transcript_text.index(ledger, 256, 1) |> should.equal(Ok(1))
  candidates(ledger, "ünï") |> should.equal(Some(["b", "c"]))
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  let assert Ok(_) =
    store_fixture.write(ledger, "DELETE FROM transcript WHERE seq=3", [])
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "café ünï") |> should.equal(Some(["c"]))

  // A rewritten row is read again, under any build: the trigger, not the
  // writer, sends it back.
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE transcript SET payload=? WHERE seq=2", [
      sqlight.blob(transcript_codec.pack(types.User("now git.klbr.net too"))),
    ])
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  transcript_text.drain(ledger, fn() { True })
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))
  candidates(ledger, "nothing to see") |> should.equal(Some([]))

  // A removed row leaves the index, and so does one still waiting for it.
  insert(ledger, "a", 4, "git.klbr.net again")
  let assert Ok(_) =
    store_fixture.write(ledger, "DELETE FROM transcript WHERE seq IN (1,4)", [])
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["b"]))
  let assert Ok(left) =
    store.query(ledger, fn(db) {
      albedo_sqlite.rows(
        "SELECT rowid FROM transcript_text WHERE transcript_text MATCH '\"klb\"' UNION ALL SELECT seq FROM transcript_text_pending",
        on: db,
        with: [],
        expecting: decode.field(0, decode.int, decode.success),
      )
    })
  left |> should.equal([2])
  runtime.stop(host)
}

/// A sweep commits to the index only for a full batch, and what it leaves
/// waiting is still found.
pub fn a_sweep_indexes_only_full_batches_test() -> Nil {
  let #(host, ledger) = fixture()
  let assert Ok(_) = transcript_text.install(ledger)
  let sweep = fn(more) {
    transcript_text.drain_batches(ledger, fn() { more })
    pending(ledger)
  }

  int.range(from: 1, to: 64, with: Nil, run: fn(_, seq) {
    insert(ledger, "a", seq, "git.klbr.net")
  })
  sweep(True) |> list.length |> should.equal(63)
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a"]))
  insert(ledger, "b", 64, "git.klbr.net")
  sweep(True) |> should.equal([])
  candidates(ledger, "git.klbr.net") |> should.equal(Some(["a", "b"]))

  // One large row is a batch by its bytes. The small older row stays behind.
  let large = string.repeat("x", 262_144)
  insert(ledger, "c", 65, "small tail")
  insert(ledger, "a", 66, large)
  sweep(True) |> should.equal([65])
  candidates(ledger, "small tail") |> should.equal(Some(["c"]))

  // A sweep past its deadline stops after one turn, however much waits.
  insert(ledger, "a", 67, large)
  insert(ledger, "a", 68, large)
  sweep(False) |> should.equal([65, 67])
  sweep(True) |> should.equal([65])
  transcript_text.drain(ledger, fn() { True })
  pending(ledger) |> should.equal([])
  runtime.stop(host)
}

/// The seqs still waiting for the index, oldest first.
fn pending(ledger: store.Store) -> List(Int) {
  let assert Ok(seqs) =
    store_fixture.read(
      ledger,
      "SELECT seq FROM transcript_text_pending ORDER BY seq",
      [],
      decode.field(0, decode.int, decode.success),
    )
  seqs
}

fn fixture() -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  list.each(["a", "b", "c"], fn(session) {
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
  })
  #(host, ledger)
}

fn insert(ledger: store.Store, session: String, seq: Int, text: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
      [
        sqlight.int(seq),
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

fn candidates(ledger: store.Store, pattern: String) -> Option(List(String)) {
  let assert Ok(needle) = search.needle(pattern)
  let assert Ok(found) = search.candidates(storage.host(ledger), needle)
  option.map(found, fn(sessions) {
    set.to_list(sessions) |> list.sort(string.compare)
  })
}
