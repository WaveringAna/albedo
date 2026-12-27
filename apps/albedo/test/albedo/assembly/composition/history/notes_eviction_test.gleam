//// What the notes layer takes as evicted when the strategy's kept tail does
//// not end the way the history does. Catches notes that silently skip a
//// compaction: a strategy that kept nothing verbatim, or a projection that
//// rewrote the newest input (an elided image, a repaired replay), left the
//// notes unwritten. The layer only reads a `Context`, so a scripted
//// summarizer sees what it is asked.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_notes/extension as notes
import albedo_ext_notes/generated/sql/extension_sql
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should

const fold = types.User("<stored fold>")

const history = [
  types.User("first question"),
  types.Assistant("first answer"),
  types.User("second question"),
  types.Assistant("second answer"),
]

fn layer() -> compaction.Notes {
  let assert [layer] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.NotesPlugin(layer) -> Ok(layer)
        _ -> Error(Nil)
      }
    })
  layer
}

fn context(
  handle: storage.Storage,
  asked: Subject(List(types.Input)),
) -> compaction.Context {
  compaction.Context(
    canonical_prefix: None,
    session: "notes-eviction",
    model: "model",
    source: "model",
    capacity: Some(compaction.Capacity(1_000_000, "test")),
    session_window: None,
    force: True,
    summarize: fn(request: compaction.SummaryRequest) {
      process.send(asked, compaction.row_inputs(request.evicted))
      Ok(compaction.Summary("the notes", False, None))
    },
    prior: compaction.no_prior,
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { False },
    current: None,
    storage: handle,
    sizing: compaction.estimated_sizing(
      size.Route("", "notes-eviction", size.by_bytes),
      "",
      [],
    ),
    prefix_revision: fn() { None },
  )
}

/// What the summarizer was asked to write notes from after the strategy
/// compacted `history` down to `kept`.
fn evicted(kept: List(types.Input)) -> List(List(types.Input)) {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let handle = storage.new(ledger, "notes", notes.tables)
  let assert Ok(Nil) = storage.query(handle, extension_sql.initialise_schema)
  let asked = process.new_subject()
  let rows =
    row.history(
      list.index_map(history, fn(input, index) {
        transcript.Entry(
          input,
          None,
          None,
          None,
          Some(transcript.SourceRef("s", index + 1)),
          None,
          True,
        )
      }),
    )
    |> result.unwrap([])
  let kept_rows = list.drop(rows, list.length(rows) - list.length(kept))
  let assert Ok(_) =
    layer().compact(
      context(handle, asked),
      rows,
      compaction.Prepared([row.wrote(fold), ..kept_rows], None, True, 1),
    )
  drain(asked, [])
}

fn drain(
  asked: Subject(List(types.Input)),
  seen: List(List(types.Input)),
) -> List(List(types.Input)) {
  case process.receive(asked, 0) {
    Ok(one) -> drain(asked, [one, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

pub fn a_strategy_that_kept_nothing_evicts_the_whole_history_test() -> Nil {
  evicted([]) |> should.equal([history])
}

pub fn a_rewritten_newest_input_still_matches_the_kept_tail_test() -> Nil {
  evicted([
    types.User("second question"),
    types.Assistant("second answer, as the projection rewrote it"),
  ])
  |> should.equal([
    [types.User("first question"), types.Assistant("first answer")],
  ])
}

pub fn a_kept_tail_without_a_user_message_evicts_through_it_test() -> Nil {
  // The cut moves forward to a user message, so a unit is never split: with
  // none left in the kept tail, the whole history leaves.
  evicted([types.Assistant("second answer")]) |> should.equal([history])
}

pub fn a_matching_tail_evicts_only_what_precedes_it_test() -> Nil {
  evicted([types.User("second question"), types.Assistant("second answer")])
  |> should.equal([
    [types.User("first question"), types.Assistant("first answer")],
  ])
}
