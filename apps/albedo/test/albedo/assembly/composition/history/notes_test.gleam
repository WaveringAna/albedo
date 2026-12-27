//// The notes layer against a model of what the model's notes hold, over
//// generated sequences of turns, compactions and projections. Catches a
//// rewrite that loses the previous notes, retells history an earlier rewrite
//// already covered, or skips history a failed rewrite left uncovered; notes
//// that do not lead the request right after the strategy's folds; notes kept
//// or shown after truncation removed history they describe, whether the
//// extension followed the truncation or a build without its follower left
//// them behind, even once a retry asks the same questions again; a follower
//// that fails where the table was never created; a failed
//// rewrite that fails the compaction or replaces the notes; and a cached
//// replay that is not tried first. Fixed cases cover notes read through
//// another provider's projection or after image elision, notes an older
//// build rewrote, a session deleted where the table was never created, and
//// the table as builds before the digest made it. The layer only sees a `Context` and a
//// strategy's `Prepared`, so it runs here with a scripted summarizer; its
//// store needs albedo's core tables, which the extension's own test root does
//// not have.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/history/conversation
import albedo/records/history/history
import albedo/records/storage/images
import albedo/runtime/request/view
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/support/store_fixture
import albedo_ext_notes/extension as notes
import albedo_ext_notes/generated/sql/extension_sql
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/image_codec
import albedo_sdk/note
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/transcript_codec
import albedo_sdk/worktree
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import qcheck
import sqlight

type Op {
  Turn
  /// The strategy compacts, keeping the newest `keep` units verbatim.
  /// `fail` is which rewrites fail: none, a cached replay only, or all.
  Compact(keep: Int, replay: Bool, fail: Fail)
  Project
  /// History loses everything after its first `units` units. `followed` is
  /// whether the extension's follower saw it; notes left by a build without
  /// one are stale when they cover more than what remains.
  Truncate(units: Int, followed: Bool)
  /// A truncation, then a turn that asks again what the first lost turn
  /// asked: the user messages match the old ones, the answers do not.
  Retry(units: Int, followed: Bool)
}

type Fail {
  Never
  ReplayOnly
  Always
}

fn op_generator() -> qcheck.Generator(Op) {
  qcheck.from_weighted_generators(#(4, qcheck.return(Turn)), [
    #(3, {
      use keep <- qcheck.bind(qcheck.bounded_int(1, 3))
      use replay <- qcheck.bind(qcheck.bool())
      use fail <- qcheck.map(
        qcheck.from_weighted_generators(#(3, qcheck.return(Never)), [
          #(1, qcheck.return(ReplayOnly)),
          #(1, qcheck.return(Always)),
        ]),
      )
      Compact(keep, replay, fail)
    }),
    #(1, qcheck.return(Project)),
    #(1, {
      use units <- qcheck.bind(qcheck.bounded_int(0, 4))
      use followed <- qcheck.map(qcheck.bool())
      Truncate(units, followed)
    }),
    #(1, {
      use units <- qcheck.bind(qcheck.bounded_int(0, 3))
      use followed <- qcheck.map(qcheck.bool())
      Retry(units, followed)
    }),
  ])
}

/// What the model's notes hold: their text, and how many history inputs the
/// last successful rewrite covered.
type Model {
  Model(history: List(types.Input), notes: Option(String), covered: Int)
}

type Asked {
  Asked(
    previous: Option(String),
    evicted: List(types.Input),
    replay: Option(List(types.Input)),
  )
}

const fold = types.User("<stored fold>")

fn units(history: List(types.Input)) -> Int {
  list.count(history, compaction.is_user)
}

/// The newest `keep` units of `history`.
fn tail(history: List(types.Input), keep: Int) -> List(types.Input) {
  let drop = int.max(0, units(history) - keep)
  history |> list.drop(2 * drop)
}

fn context(
  ledger: store.Store,
  log: Subject(Asked),
  replay: Bool,
  fail: Fail,
  current: List(types.Input),
  written: String,
) -> compaction.Context {
  compaction.Context(
    canonical_prefix: None,
    session: "notes",
    model: "model",
    source: "model",
    capacity: Some(compaction.Capacity(1_000_000, "test")),
    session_window: None,
    force: True,
    summarize: fn(request: compaction.SummaryRequest) {
      process.send(
        log,
        Asked(
          request.previous,
          compaction.row_inputs(request.evicted),
          option.map(request.replay, compaction.row_inputs),
        ),
      )
      case fail, request.replay {
        Always, _ | ReplayOnly, Some(_) ->
          Error(compaction.Failed("scripted failure"))
        _, _ -> Ok(compaction.Summary(written, False, None))
      }
    },
    prior: compaction.no_prior,
    images: types.any_images,
    compacting: fn(_) { Nil },
    project: compaction.unprojected,
    replayable: fn() { replay },
    current: case replay {
      True -> Some(rows(current))
      False -> None
    },
    storage: storage.new(ledger, "notes", notes.tables),
    sizing: compaction.estimated_sizing(
      size.Route("", "notes-test", size.by_bytes),
      "",
      [],
    ),
    prefix_revision: fn() { None },
  )
}

fn rows(inputs: List(types.Input)) -> List(compaction.Row) {
  list.index_map(inputs, fn(input, index) {
    transcript.Entry(
      input,
      None,
      None,
      None,
      Some(transcript.SourceRef("s", index + 1)),
      None,
      True,
    )
  })
  |> row.history
  |> result.unwrap([])
}

fn prepared_rows(
  history: List(types.Input),
  kept: List(types.Input),
  observed: Option(compaction.Observation),
  compacted: Bool,
) -> compaction.Prepared {
  let history_rows = rows(history)
  let #(_, kept_rows) =
    list.split(history_rows, list.length(history_rows) - list.length(kept))
  compaction.Prepared([row.wrote(fold), ..kept_rows], observed, compacted, 1)
}

fn observation() -> compaction.Observation {
  compaction.Observation("fake", "ok", "fake", "", None, None, None, None, None)
}

fn drain(log: Subject(Asked), asked: List(Asked)) -> List(Asked) {
  case process.receive(log, 0) {
    Ok(one) -> drain(log, [one, ..asked])
    Error(Nil) -> list.reverse(asked)
  }
}

fn layer() -> compaction.Notes {
  let assert [plugin] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.NotesPlugin(layer) -> Ok(layer)
        _ -> Error(Nil)
      }
    })
  plugin
}

fn follower() -> follow.Follower {
  let assert [plugin] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.FollowPlugin(follower) -> Ok(follower)
        _ -> Error(Nil)
      }
    })
  plugin
}

fn step(
  ledger: store.Store,
  layer: compaction.Notes,
  model: Model,
  op: Op,
  index: Int,
) -> Model {
  case op {
    // A question is named by its place, so a turn after a truncation asks
    // what the lost one asked and gets another answer, as a retry does.
    Turn -> {
      Model(
        ..model,
        history: list.append(model.history, [
          types.User("question " <> int.to_string(units(model.history))),
          types.Assistant("answer " <> int.to_string(index)),
        ]),
      )
    }
    Project -> {
      let log = process.new_subject()
      let kept = tail(model.history, 1)
      let assert Ok(apply) =
        layer.read(
          context(ledger, log, False, Never, [], ""),
          rows(model.history),
        )
      let prepared =
        apply(prepared_rows(model.history, kept, Some(observation()), False))
      drain(log, []) |> should.equal([])
      check_shown(prepared, model, kept)
      model
    }
    Retry(units, followed) ->
      step(ledger, layer, model, Truncate(units, followed), index)
      |> step(ledger, layer, _, Turn, index)
    Truncate(units, followed) -> truncate_step(ledger, model, units, followed)
    Compact(keep, replay, fail) ->
      compact_step(ledger, layer, model, keep, replay, fail, index)
  }
}

fn truncate_step(
  ledger: store.Store,
  model: Model,
  units: Int,
  followed: Bool,
) -> Model {
  let history = list.take(model.history, 2 * units)
  let assert Ok(Nil) = case followed {
    True ->
      storage.query(storage.new(ledger, "notes", notes.tables), fn(db) {
        follower()(
          follow.Context(db, worktree.no_origins()),
          follow.Truncated("notes", 2 * units),
        )
      })
    False -> Ok(Nil)
  }
  case followed || model.covered > list.length(history) {
    True -> Model(history:, notes: None, covered: 0)
    False -> Model(..model, history:)
  }
}

fn compact_step(
  ledger: store.Store,
  layer: compaction.Notes,
  model: Model,
  keep: Int,
  replay: Bool,
  fail: Fail,
  index: Int,
) -> Model {
  let log = process.new_subject()
  let kept = tail(model.history, keep)
  let evicted =
    list.take(model.history, list.length(model.history) - list.length(kept))
  let written = "notes after step " <> int.to_string(index) <> "."
  let current = list.append(model.history, [types.User("current")])
  let assert Ok(prepared) =
    layer.compact(
      context(ledger, log, replay, fail, current, written),
      rows(model.history),
      prepared_rows(model.history, kept, Some(observation()), True),
    )
  let fresh = list.drop(evicted, model.covered)
  let separate = Asked(model.notes, fresh, None)
  let #(want_asked, succeeds) = case fresh, replay, fail {
    [], _, _ -> #([], False)
    _, True, Never -> #([Asked(None, [], Some(current))], True)
    _, True, ReplayOnly -> #([Asked(None, [], Some(current)), separate], True)
    _, True, Always -> #([Asked(None, [], Some(current)), separate], False)
    _, False, Always -> #([separate], False)
    _, False, _ -> #([separate], True)
  }
  drain(log, []) |> should.equal(want_asked)
  let model = case succeeds {
    True -> Model(..model, notes: Some(written), covered: list.length(evicted))
    False -> model
  }
  check_shown(prepared, model, kept)
  // A failed rewrite says so, and the compaction still stands.
  let assert Some(seen) = prepared.observation
  string.contains(seen.source, "notes refresh failed")
  |> should.equal(fresh != [] && !succeeds)
  prepared.compacted |> should.be_true
  model
}

/// The notes lead the request right after the strategy's folds, and nothing
/// else moves.
fn check_shown(
  prepared: compaction.Prepared,
  model: Model,
  kept: List(types.Input),
) -> Nil {
  case model.notes {
    None -> compaction.row_inputs(prepared.rows) |> should.equal([fold, ..kept])
    Some(text) -> {
      let assert [first, types.User(handoff), ..rest] =
        compaction.row_inputs(prepared.rows)
      #(first, rest) |> should.equal(#(fold, kept))
      note.is_from("compaction notes", handoff) |> should.be_true
      string.contains(handoff, text) |> should.be_true
    }
  }
}

pub fn notes_follow_what_each_compaction_evicted_test() -> Nil {
  let #(ledger, layer) = start()
  use ops <- albedo_property.run(
    120,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(0, 18)),
  )
  replay(ledger, layer, ops)
}

/// Regression: notes from before a rewind no follower saw stayed in the
/// request once a retry asked the evicted questions again, because only the
/// user messages were checked.
pub fn a_retried_rewind_leaves_the_old_notes_stale_test() -> Nil {
  let #(ledger, layer) = start()
  replay(ledger, layer, [
    Turn,
    Turn,
    Turn,
    Compact(keep: 1, replay: False, fail: Never),
    Retry(units: 1, followed: False),
    Turn,
    Project,
  ])
}

fn start() -> #(store.Store, compaction.Notes) {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "notes", notes.tables),
      extension_sql.initialise_schema,
    )
  #(ledger, layer())
}

fn replay(ledger: store.Store, layer: compaction.Notes, ops: List(Op)) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(ledger, "DELETE FROM compaction_notes", [])
  list.index_fold(ops, Model([], None, 0), fn(model, op, index) {
    step(ledger, layer, model, op, index)
  })
  Nil
}

/// Followers run for a quarantined extension too, which may never have
/// created its table: a rewind there has nothing to forget and must not fail.
pub fn a_rewind_without_the_notes_table_forgets_nothing_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    storage.query(storage.new(ledger, "notes", notes.tables), fn(db) {
      follower()(
        follow.Context(db, worktree.no_origins()),
        follow.Truncated("notes", 0),
      )
    })
  Nil
}

fn cleaner() -> extension.Cleaner {
  let assert [plugin] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.CleanPlugin(clean) -> Ok(clean)
        _ -> Error(Nil)
      }
    })
  plugin
}

fn migration() -> extension.Migration {
  let assert [plugin] =
    list.filter_map(notes.extension().plugins, fn(plugin) {
      case plugin {
        extension.MigrationPlugin(migration) -> Ok(migration)
        _ -> Error(Nil)
      }
    })
  plugin
}

/// Whether the layer puts notes in the request for `history`.
fn shown(
  ledger: store.Store,
  layer: compaction.Notes,
  history: List(types.Input),
  kept: List(types.Input),
) -> Bool {
  let assert Ok(apply) =
    layer.read(
      context(ledger, process.new_subject(), False, Never, [], ""),
      rows(history),
    )
  let prepared = apply(prepared_rows(history, kept, Some(observation()), False))
  compaction.row_inputs(prepared.rows) != [fold, ..kept]
}

/// One compaction that keeps `kept` and writes `written`; what it asked.
fn compact_once(
  ledger: store.Store,
  layer: compaction.Notes,
  history: List(types.Input),
  kept: List(types.Input),
  written: String,
) -> List(Asked) {
  let log = process.new_subject()
  let assert Ok(_) =
    layer.compact(
      context(ledger, log, False, Never, [], written),
      rows(history),
      prepared_rows(history, kept, Some(observation()), True),
    )
  drain(log, [])
}

fn replay_item(protocol: types.Protocol, body: json.Json) -> types.Input {
  let assert Ok(item) =
    json.parse(json.to_string(body), types.replay_decoder(protocol))
  types.Replay(item)
}

fn chat_reply(text: String, call: String) -> types.Input {
  replay_item(
    types.ChatCompletions,
    json.object([
      #("role", json.string("assistant")),
      #("content", json.string(text)),
      #(
        "tool_calls",
        json.preprocessed_array([
          json.object([
            #("id", json.string(call)),
            #("type", json.string("function")),
            #(
              "function",
              json.object([
                #("name", json.string("python")),
                #("arguments", json.string("{}")),
              ]),
            ),
          ]),
        ]),
      ),
    ]),
  )
}

fn responses_reply(text: String, call: String) -> List(types.Input) {
  [
    replay_item(
      types.Responses,
      json.object([
        #("type", json.string("message")),
        #("role", json.string("assistant")),
        #(
          "content",
          json.preprocessed_array([
            json.object([
              #("type", json.string("output_text")),
              #("text", json.string(text)),
            ]),
          ]),
        ),
      ]),
    ),
    replay_item(
      types.Responses,
      json.object([
        #("type", json.string("function_call")),
        #("call_id", json.string(call)),
        #("name", json.string("python")),
        #("arguments", json.string("{}")),
      ]),
    ),
  ]
}

/// Regression: the notes' digest hashed the inputs as one provider read
/// them, so a provider switch, or the images a compaction elides from the
/// tool outputs it evicted, invalidated notes just written. The same rows
/// read as Responses items with the image elided keep them; a rewritten
/// tool result does not.
pub fn notes_outlive_another_reading_of_their_rows_test() -> Nil {
  let #(ledger, layer) = start()
  let assert Ok(picture) = types.image("image/png", "iVBORw0KGgo=", 2, 2, 8)
  let kept = [types.User("q2"), types.Assistant("a2")]
  let read = fn(reply, output) {
    list.flatten([[types.User("q1")], reply, [output], kept])
  }
  let chat =
    read(
      [chat_reply("looking", "c1")],
      types.ToolOutput("c1", "out", [picture]),
    )
  let log = process.new_subject()
  let base = context(ledger, log, False, Never, [], "notes.")
  let canonical = list.take(chat, 3)
  let stable =
    compaction.Context(
      ..base,
      canonical_prefix: Some(fn(_) { Ok(rows(canonical)) }),
    )
  let prepared = prepared_rows(chat, kept, Some(observation()), True)
  let assert Ok(_) = layer.compact(stable, rows(chat), prepared)
  let assert [_] = drain(log, [])
  let responses =
    read(
      responses_reply("looking", "c1"),
      types.ToolOutput("c1", image_codec.elision_marker("out"), []),
    )
  // A provider can omit reasoning, refusal text, or another saved part.
  let projected = list.drop(responses, 2)
  let projected = [types.User("q1"), ..projected]
  let assert Ok(apply) = layer.read(stable, rows(projected))
  let view = apply(prepared)
  assert view.rows != prepared.rows
  let prepared_responses =
    prepared_rows(responses, kept, Some(observation()), True)
  let assert Ok(_) = layer.compact(stable, rows(responses), prepared_responses)
  assert drain(log, []) == []
  let rewritten =
    compaction.Context(
      ..base,
      canonical_prefix: Some(fn(_) {
        Ok(
          rows([
            types.User("q1"),
            chat_reply("looking", "c1"),
            types.ToolOutput("c1", "other", []),
          ]),
        )
      }),
    )
  let assert Ok(apply) = layer.read(rewritten, rows(responses))
  let view = apply(prepared_responses)
  assert view.rows == prepared_responses.rows
}

/// Regression: an older build that compacts rewrites the notes' text and
/// cut and leaves the digest it does not know, so after the next upgrade
/// that digest attached its notes to a prefix that still matched. The
/// digest binds the text and cut, so they are stale instead.
pub fn notes_an_older_build_rewrote_are_stale_test() -> Nil {
  let #(ledger, layer) = start()
  let kept = [types.User("q2"), types.Assistant("a2")]
  let history = [types.User("q1"), types.Assistant("a1"), ..kept]
  let _ = compact_once(ledger, layer, history, kept, "notes.")
  assert shown(ledger, layer, history, kept)
  let cut = compaction.cut_of([types.User("q1"), types.Assistant("a1")])
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO compaction_notes(session,users,fingerprint,text) VALUES(?,?,?,?) ON CONFLICT(session) DO UPDATE SET users=excluded.users,fingerprint=excluded.fingerprint,text=excluded.text",
      [
        sqlight.text("notes"),
        sqlight.int(cut.users),
        sqlight.text(cut.fingerprint),
        sqlight.text("an older build's notes."),
      ],
    )
  assert !shown(ledger, layer, history, kept)
}

/// Regression: deleting a session ran the notes cleaner's `DELETE` on a
/// table a quarantined extension never created, which failed the deletion.
pub fn deleting_a_session_without_the_notes_table_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = store.query(ledger, fn(db) { cleaner()(db, "notes") })
  Nil
}

/// The table as builds before the digest made it, with their notes, is
/// upgraded by the extension's migration: those notes have no digest, so
/// they are neither shown nor extended, and the next compaction writes notes
/// that are.
pub fn the_table_from_before_digests_is_upgraded_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "CREATE TABLE compaction_notes(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,text TEXT NOT NULL)",
      [],
    )
  let kept = [types.User("q2"), types.Assistant("a2")]
  let history = [types.User("q1"), types.Assistant("a1"), ..kept]
  let cut = compaction.cut_of([types.User("q1"), types.Assistant("a1")])
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO compaction_notes(session,users,fingerprint,text) VALUES(?,?,?,?)",
      [
        sqlight.text("notes"),
        sqlight.int(cut.users),
        sqlight.text(cut.fingerprint),
        sqlight.text("old notes."),
      ],
    )
  // Startup: the extension's tables, then its migration.
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "notes", notes.tables),
      extension_sql.initialise_schema,
    )
  let assert extension.SchemaMigration(_, _, apply) = migration()
  let assert Ok(Nil) = store.query(ledger, apply)
  let layer = layer()
  assert !shown(ledger, layer, history, kept)
  let assert [Asked(None, _, None)] =
    compact_once(ledger, layer, history, kept, "notes.")
  assert shown(ledger, layer, history, kept)
}

pub fn notes_survive_more_output_in_the_same_turn_test() -> Nil {
  let #(ledger, layer) = start()
  let first = [types.User("q"), types.Assistant("first")]
  let assert [_] = compact_once(ledger, layer, first, [], "first notes")
  let extra = types.Assistant("second")
  let grown = list.append(first, [extra])
  assert shown(ledger, layer, grown, [])
  let assert [Asked(Some("first notes"), fresh, None)] =
    compact_once(ledger, layer, grown, [], "updated notes")
  assert list.contains(fresh, extra)
  assert compact_once(ledger, layer, grown, [], "again") == []
}

fn picture() -> types.Image {
  let assert Ok(picture) = types.image("image/png", "iVBORw0KGgo=", 2, 2, 8)
  picture
}

fn rewind(ledger: store.Store) -> Nil {
  let assert Ok(_) =
    history.rewind(ledger, [], "notes", "archive", 1, None, None)
  Nil
}

fn shake(ledger: store.Store) -> Nil {
  let assert Ok(_) =
    images.shake(ledger, "notes", [types.image_identity(picture())], False)
  Nil
}

fn fit(ledger: store.Store) -> Nil {
  let assert Ok(scaled) =
    types.stored_image("image/png", "scaled", 32, fn() { Error(Nil) }, 1, 1, 8)
  let assert Ok(_) =
    store.query(ledger, conversation_sql.commit_fits(
      _,
      "notes",
      transcript_codec.pack_fit("scaled", "unscaled", scaled),
      Some(0),
      Some("provider"),
    ))
  Nil
}

fn deleted_and_back(ledger: store.Store) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "CREATE TEMP TABLE kept AS SELECT * FROM compaction_notes",
      [],
    )
  let assert Ok(Nil) = store.query(ledger, fn(db) { cleaner()(db, "notes") })
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO compaction_notes SELECT * FROM kept",
      [],
    )
  Nil
}

fn request(ledger: store.Store, layer: compaction.Notes) -> #(Bool, Bool) {
  let reads = process.new_subject()
  let assert Ok(entries) = conversation.load_sources(ledger, "notes")
  let rows =
    entries
    |> list.map(fn(entry) {
      transcript.Entry(..entry.entry, source: Some(entry.source))
    })
    |> row.history
    |> result.unwrap([])
  let assert Ok(apply) =
    layer.read(
      compaction.Context(
        ..context(ledger, process.new_subject(), False, Never, [], ""),
        canonical_prefix: Some(fn(_) {
          process.send(reads, Nil)
          Ok(rows)
        }),
        prefix_revision: fn() { view.prefix_revision(ledger, "notes", None) },
      ),
      rows,
    )
  let kept = [row.wrote(fold), ..rows]
  let shown =
    apply(compaction.Prepared(kept, Some(observation()), False, 1)).rows
  #(shown != kept, process.receive(reads, 0) == Ok(Nil))
}

pub fn notes_are_read_again_once_their_rows_may_have_changed_test() -> Nil {
  let rows = [
    types.UserImage("q1", [picture()]),
    types.Assistant("a1"),
    types.User("q2"),
    types.Assistant("a2"),
  ]
  use #(change, after) <- list.each([
    #(fn(_) { Nil }, #(True, False)),
    #(rewind, #(False, True)),
    #(shake, #(False, True)),
    #(fit, #(True, True)),
    #(deleted_and_back, #(True, True)),
  ])
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(Nil) = store_fixture.publish_defaults(ledger, ["notes"])
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO sessions(id, cwd, model, protocol) VALUES('notes', '/tmp', 'model', 'chat_completions')",
      [],
    )
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "notes",
      rows,
      session_info.Idle,
      Some("provider"),
    )
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "notes", notes.tables),
      extension_sql.initialise_schema,
    )
  let assert [_] =
    compact_once(ledger, layer(), rows, list.drop(rows, 2), "notes.")
  request(ledger, layer()) |> should.equal(#(True, True))
  change(ledger)
  request(ledger, layer()) |> should.equal(after)
}
