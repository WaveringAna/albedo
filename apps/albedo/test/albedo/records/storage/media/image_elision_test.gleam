//// Tool output images a compaction evicts, or that outlive the image
//// retention, are elided from their rows (`images.elide_evicted`,
//// `images.elide_older_than`), and a payload goes once no row names it.
////
//// Defects: an elided row that keeps its images or loses its text; a
//// retained call's or a person's upload's image dropped; a payload a
//// surviving row still names released; one nothing names kept; a cutoff
//// that reaches younger rows or misses older ones; a changed-row count that
//// disagrees with the rows changed. Generated histories of uploads and tool
//// outputs over a few shared images, then evictions and expiries, run
//// against a model of which rows still hold their images. Only tool output
//// images go: uploads are part of the saved compaction cut.

import albedo/records/history/conversation
import albedo/records/storage/images
import albedo/records/storage/sessions/family
import albedo/runtime
import albedo/support/store_fixture
import albedo/support/stored_rows
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import qcheck.{type Generator}
import sqlight

type Row {
  /// A person's message with these images.
  Upload(images: List(Int))
  /// The output of call `call-<index>` with these images.
  Output(images: List(Int))
}

type Op {
  /// A compaction keeps the calls whose flag is set, by row index.
  Evict(retained: List(Bool))
  /// Rows written before `cutoff` (row `i` was written `i` after the
  /// case's base time) expire.
  Expire(cutoff: Int)
}

pub fn elided_rows_and_released_payloads_follow_the_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  use #(rows, ops) <- albedo_property.run(
    60,
    qcheck.tuple2(
      qcheck.generic_list(row(), qcheck.bounded_int(1, 8)),
      qcheck.generic_list(op(), qcheck.bounded_int(1, 3)),
    ),
  )
  // Each case has a session of its own; earlier cases' payloads stay named
  // by their rows, so only this session's images are compared.
  let case_ =
    unique_integer([atom.create("positive"), atom.create("monotonic")])
  let session = "elision-" <> int.to_string(case_)
  // Later cases are written earlier, so no case's cutoff reaches the rows
  // of one before it.
  let base = 1_000_000_000_000_000 - case_ * 100
  let before = hashes(ledger)
  let assert Ok(_) = conversation.create(ledger, info(session))
  let assert Ok(_) =
    conversation.commit(
      ledger,
      session,
      list.index_map(rows, fn(row, index) { input(case_, row, index) }),
      session_info.Idle,
    )
  stamp(ledger, session, base, list.length(rows))
  let elided =
    list.fold(ops, set.new(), fn(elided, op) {
      let now = case op {
        Evict(retained:) -> {
          let kept =
            list.index_map(rows, fn(_, index) { index })
            |> list.filter(fn(index) {
              list.drop(retained, index) |> list.first == Ok(True)
            })
            |> list.map(call_id)
          let assert Ok(changed) = images.elide_evicted(ledger, session, kept)
          let now =
            outputs_with_images(rows)
            |> list.filter(fn(index) { !list.contains(kept, call_id(index)) })
            |> set.from_list
          assert changed == set.size(set.difference(now, elided))
          now
        }
        Expire(cutoff:) -> {
          let assert Ok(changed) =
            images.elide_older_than(ledger, base + cutoff, fn(_) { False })
          let now =
            outputs_with_images(rows)
            |> list.filter(fn(index) { index < cutoff })
            |> set.from_list
          assert changed == set.size(set.difference(now, elided))
          now
        }
      }
      let elided = set.union(elided, now)
      check(ledger, session, case_, rows, elided, before)
      elided
    })
  let _ = elided
  Nil
}

fn row() -> Generator(Row) {
  // Few images, so rows share them and a payload can outlive one row.
  let images =
    qcheck.generic_list(qcheck.bounded_int(0, 3), qcheck.bounded_int(0, 2))
  qcheck.from_generators(qcheck.map(images, Output), [
    qcheck.map(images, Upload),
  ])
}

fn op() -> Generator(Op) {
  qcheck.from_generators(
    qcheck.map(
      qcheck.generic_list(qcheck.bool(), qcheck.constant(8)),
      fn(retained) { Evict(retained:) },
    ),
    [qcheck.map(qcheck.bounded_int(0, 9), fn(cutoff) { Expire(cutoff:) })],
  )
}

fn input(case_: Int, row: Row, index: Int) -> types.Input {
  let image = fn(n) { image(case_, n) }
  case row {
    Upload(images:) ->
      types.UserImage(
        "upload " <> int.to_string(index),
        list.map(images, image),
      )
    Output(images:) ->
      types.ToolOutput(call_id(index), output(index), list.map(images, image))
  }
}

fn call_id(index: Int) -> String {
  "call-" <> int.to_string(index)
}

fn output(index: Int) -> String {
  // Long enough to be compressed once its images are gone.
  "output " <> int.to_string(index) <> string.repeat(" and more", 100)
}

/// Indexes of the tool outputs that hold images: only those can be elided.
fn outputs_with_images(rows: List(Row)) -> List(Int) {
  list.index_map(rows, fn(row, index) { #(row, index) })
  |> list.filter_map(fn(pair) {
    case pair.0 {
      Output(images: [_, ..]) -> Ok(pair.1)
      _ -> Error(Nil)
    }
  })
}

/// Row `i` of the session was written at `base + i`.
fn stamp(ledger: store.Store, session: String, base: Int, count: Int) -> Nil {
  let assert Ok(seqs) =
    store_fixture.read(
      ledger,
      "SELECT seq FROM transcript WHERE session=? ORDER BY seq",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  assert list.length(seqs) == count
  list.index_map(seqs, fn(seq, index) {
    let assert Ok(_) =
      store_fixture.write(
        ledger,
        "UPDATE transcript SET timestamp=? WHERE session=? AND seq=?",
        [sqlight.int(base + index), sqlight.text(session), sqlight.int(seq)],
      )
    Nil
  })
  Nil
}

/// Elided outputs keep their text and lose their images; every other row
/// reads back its images; the payloads this case added are exactly those a
/// row still names, and no earlier case's payload went.
fn check(
  ledger: store.Store,
  session: String,
  case_: Int,
  rows: List(Row),
  elided: set.Set(Int),
  before: List(String),
) -> Nil {
  let data = fn(n) { data(case_, n) }
  let assert Ok(entries) = conversation.load_entries(ledger, session)
  assert list.length(entries) == list.length(rows)
  let named =
    list.zip(rows, entries)
    |> list.index_map(fn(pair, index) {
      let #(row, entry) = pair
      case row, entry.input {
        Upload(images:), types.UserImage(_, stored) -> {
          assert list.map(stored, read) == list.map(images, data)
          images
        }
        Output(images:), types.ToolOutput(call, text, stored) -> {
          assert call == call_id(index)
          // An elided output keeps its text and says the images went.
          assert string.starts_with(text, output(index))
          case set.contains(elided, index) {
            True -> {
              assert stored == []
              assert text != output(index)
              []
            }
            False -> {
              assert text == output(index)
              assert list.map(stored, read) == list.map(images, data)
              images
            }
          }
        }
        _, other -> panic as { "row changed kind: " <> string.inspect(other) }
      }
    })
    |> list.flatten
    |> set.from_list
  let now = hashes(ledger)
  assert list.all(before, list.contains(now, _))
  assert list.length(now) == list.length(before) + set.size(named)
  // Rows that name images stay readable by the scans that release them.
  let compressed = stored_rows.compressed(ledger)
  list.index_map(entries, fn(entry, index) {
    let assert Some(source) = entry.source
    case list.contains(outputs_with_images(rows), index) {
      True -> {
        assert list.contains(compressed, source.seq)
          == set.contains(elided, index)
      }
      False -> Nil
    }
  })
  Nil
}

fn hashes(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store_fixture.read(
      ledger,
      "SELECT hash FROM images",
      [],
      decode.field(0, decode.string, decode.success),
    )
  found
}

fn read(image: types.Image) -> String {
  let assert types.StoredData(read:, ..) = types.image_data(image)
  let assert Ok(data) = read()
  data
}

/// Image `n` of case `case_`: a payload of its own, as base64.
fn data(case_: Int, n: Int) -> String {
  bit_array.base64_encode(raw(case_, n), True)
}

fn raw(case_: Int, n: Int) -> BitArray {
  <<"pixels-":utf8, int.to_string(case_):utf8, "-":utf8, int.to_string(n):utf8>>
}

/// Its byte count matches the payload, so a commit stores it apart from the
/// row as the daemon stores every image.
fn image(case_: Int, n: Int) -> types.Image {
  let assert Ok(image) =
    types.image(
      "image/png",
      data(case_, n),
      1,
      1,
      bit_array.byte_size(raw(case_, n)),
    )
  image
}

fn info(session: String) -> conversation.Info {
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
  )
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int
