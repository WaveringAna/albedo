//// The vent ledger against a map of vents, over generated sequences of
//// vents, model resolutions, user triage, deletes, listings and reopening
//// the store. Catches a vent kept without a message or with an untrimmed
//// title, a resolution that overrides the user's own decision or keeps no
//// note, a stale revision that still changes a vent, a reused id, a listing
//// out of order, and a vent lost or changed across a reopened store. A
//// titleless vent shows a title taken from its message. In process each
//// sequence gets its own store, which the daemon's single global ledger does
//// not allow. The ledger needs albedo's core tables, which the extension's
//// own test root does not have.

import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_ext_paperclips/generated/sql/ledger_sql
import albedo_ext_paperclips/ledger.{type Vent}
import albedo_ext_paperclips/notifications
import albedo_ext_paperclips/presentation
import albedo_ext_paperclips/rpc
import albedo_property
import albedo_sdk/input
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire/paperclips as wire
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should
import qcheck

type Op {
  Create(
    topic: wire.PaperclipTopic,
    title: String,
    message: String,
    session: Option(String),
  )
  /// A model closes vent number `pick` (modulo the ids seen) with `note`.
  ModelResolve(pick: Int, note: String)
  /// The user triages vent `pick`; a stale edit names an older revision.
  Triage(pick: Int, status: wire.PaperclipStatus, reply: String, stale: Bool)
  Delete(pick: Int, stale: Bool)
  List(limit: Int)
  Reopen
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn op_generator() -> qcheck.Generator(Op) {
  // A few targets, so the same vents are triaged, resolved and deleted.
  let index = qcheck.bounded_int(0, 2)
  qcheck.from_weighted_generators(
    #(4, {
      use topic <- qcheck.bind(
        pick([
          wire.PaperclipTopicHarness,
          wire.PaperclipTopicWorkflow,
          wire.PaperclipTopicBug,
          wire.PaperclipTopicUser,
          wire.PaperclipTopicOther,
        ]),
      )
      use title <- qcheck.bind(pick(["", "  spaced title  ", "a title"]))
      use message <- qcheck.bind(
        pick(["", "   ", "the build hangs", string.repeat("long words ", 12)]),
      )
      use session <- qcheck.map(qcheck.option_from(pick(["s1", "s2"])))
      Create(topic, title, message, session)
    }),
    [
      #(2, {
        use pick_ <- qcheck.bind(index)
        use note <- qcheck.map(
          pick(["", " fixed the job state ", " fixed it "]),
        )
        ModelResolve(pick_, note)
      }),
      #(3, {
        use pick_ <- qcheck.bind(index)
        use status <- qcheck.bind(
          pick([
            wire.PaperclipStatusOpen,
            wire.PaperclipStatusAcknowledged,
            wire.PaperclipStatusResolved,
            wire.PaperclipStatusDismissed,
          ]),
        )
        use reply <- qcheck.bind(pick(["", "thanks"]))
        use stale <- qcheck.map(qcheck.bool())
        Triage(pick_, status, reply, stale)
      }),
      #(1, {
        use pick_ <- qcheck.bind(index)
        use stale <- qcheck.map(qcheck.bool())
        Delete(pick_, stale)
      }),
      #(1, qcheck.map(pick([0, 1, 2, 201]), List)),
      #(1, qcheck.return(Reopen)),
    ],
  )
}

/// What a vent holds that the contract fixes, without the store's clocks.
type Kept {
  Kept(
    title: String,
    topic: wire.PaperclipTopic,
    message: String,
    reply: String,
    status: wire.PaperclipStatus,
    session: Option(String),
    resolution: String,
    resolved_by: Option(String),
    revision: Int,
  )
}

type Model {
  Model(vents: Dict(Int, Kept), next: Int, seen: List(Int))
}

fn kept(vent: Vent) -> #(Int, Kept) {
  #(
    vent.id,
    Kept(
      vent.title,
      vent.topic,
      vent.message,
      vent.reply,
      vent.status,
      vent.session,
      vent.resolution,
      vent.resolved_by,
      vent.revision,
    ),
  )
}

/// The ids to aim at: every id handed out, so deleted and live ones mix,
/// plus one that never existed.
fn target(model: Model, pick: Int) -> Int {
  let ids = list.append(model.seen, [model.next + 10])
  let assert Ok(id) = list.drop(ids, pick % list.length(ids)) |> list.first
  id
}

type Outcome {
  Done
  Refused
  Missing
  Stale
}

fn outcome(result: Result(a, ledger.Error)) -> Outcome {
  case result {
    Ok(_) -> Done
    Error(ledger.Invalid(_)) -> Refused
    Error(ledger.NotFound) -> Missing
    Error(ledger.Conflict) -> Stale
    Error(ledger.Storage(reason)) -> panic as reason
  }
}

/// The ledger in the store at `path`, and that store, to close it.
type Open {
  Open(db: store.Store, handle: storage.Storage)
}

fn open(path: String) -> Open {
  let assert Ok(db) = store_fixture.start(path, core_store.tables())
  let handle = storage.new(db, "paperclips", ledger.tables)
  let assert Ok(Nil) = storage.query(handle, ledger_sql.initialise_schema)
  Open(db, handle)
}

fn step(opened: Open, path: String, model: Model, op: Op) -> #(Open, Model) {
  let handle = opened.handle
  case op {
    Create(topic, title, message, session) ->
      create_step(opened, model, handle, topic, title, message, session)
    ModelResolve(pick, note) ->
      model_resolve_step(opened, model, handle, pick, note)
    Triage(pick, status, reply, stale) ->
      triage_step(opened, model, handle, pick, status, reply, stale)
    Delete(pick, stale) -> delete_step(opened, model, handle, pick, stale)
    List(limit) -> {
      let result = ledger.list(handle, limit)
      case limit >= 1 && limit <= 200 {
        False -> outcome(result) |> should.equal(Refused)
        True -> {
          let assert Ok(vents) = result
          list.map(vents, fn(vent) { vent.id })
          |> should.equal(
            dict.keys(model.vents)
            |> list.sort(fn(a, b) { int.compare(b, a) })
            |> list.take(limit),
          )
        }
      }
      #(opened, model)
    }
    Reopen -> {
      assert store.close(opened.db) == Ok(Nil)
      #(open(path), model)
    }
  }
}

fn create_step(
  opened: Open,
  model: Model,
  handle: storage.Storage,
  topic: wire.PaperclipTopic,
  title: String,
  message: String,
  session: Option(String),
) -> #(Open, Model) {
  let result =
    ledger.create(handle, "/work", topic, title, message, "", session)
  case string.trim(message) {
    "" -> {
      outcome(result) |> should.equal(Refused)
      #(opened, model)
    }
    _ -> {
      let assert Ok(vent) = result
      vent.id |> should.equal(model.next)
      // A titleless vent is shown under the start of its message.
      let shown = presentation.title(vent)
      case string.trim(title) {
        "" -> {
          { string.length(shown) <= 64 } |> should.be_true
          string.starts_with(
            string.replace(message, "\n", " "),
            string.replace(shown, "…", ""),
          )
          |> should.be_true
        }
        trimmed -> shown |> should.equal(trimmed)
      }
      let vent =
        Kept(
          string.trim(title),
          topic,
          message,
          "",
          wire.PaperclipStatusOpen,
          session,
          "",
          None,
          1,
        )
      #(
        opened,
        Model(
          dict.insert(model.vents, model.next, vent),
          model.next + 1,
          list.append(model.seen, [model.next]),
        ),
      )
    }
  }
}

fn model_resolve_step(
  opened: Open,
  model: Model,
  handle: storage.Storage,
  pick: Int,
  note: String,
) -> #(Open, Model) {
  let id = target(model, pick)
  let result = ledger.resolve(handle, id, note, "fixer")
  case string.trim(note), dict.get(model.vents, id) {
    "", _ -> {
      outcome(result) |> should.equal(Refused)
      #(opened, model)
    }
    _, Error(Nil) -> {
      outcome(result) |> should.equal(Missing)
      #(opened, model)
    }
    _, Ok(vent) ->
      case vent.status {
        wire.PaperclipStatusOpen | wire.PaperclipStatusAcknowledged -> {
          outcome(result) |> should.equal(Done)
          let vent =
            Kept(
              ..vent,
              status: wire.PaperclipStatusResolved,
              resolution: string.trim(note),
              resolved_by: Some("fixer"),
              revision: vent.revision + 1,
            )
          #(opened, Model(..model, vents: dict.insert(model.vents, id, vent)))
        }
        _ -> {
          // The user's own decision stands.
          outcome(result) |> should.equal(Refused)
          #(opened, model)
        }
      }
  }
}

fn triage_step(
  opened: Open,
  model: Model,
  handle: storage.Storage,
  pick: Int,
  status: wire.PaperclipStatus,
  reply: String,
  stale: Bool,
) -> #(Open, Model) {
  let id = target(model, pick)
  case dict.get(model.vents, id) {
    Error(Nil) -> {
      outcome(ledger.get(handle, id)) |> should.equal(Missing)
      #(opened, model)
    }
    Ok(vent) -> {
      let assert Ok(current) = ledger.get(handle, id)
      let revision = case stale {
        True -> current.revision - 1
        False -> current.revision
      }
      let result =
        ledger.patch(handle, ledger.Vent(..current, status:, reply:, revision:))
      case stale {
        True -> {
          outcome(result) |> should.equal(Stale)
          #(opened, model)
        }
        False -> {
          outcome(result) |> should.equal(Done)
          let vent = Kept(..vent, status:, reply:, revision: vent.revision + 1)
          #(opened, Model(..model, vents: dict.insert(model.vents, id, vent)))
        }
      }
    }
  }
}

fn delete_step(
  opened: Open,
  model: Model,
  handle: storage.Storage,
  pick: Int,
  stale: Bool,
) -> #(Open, Model) {
  let id = target(model, pick)
  case dict.get(model.vents, id) {
    Error(Nil) -> {
      outcome(ledger.delete_observed(handle, id, 1))
      |> should.equal(Missing)
      #(opened, model)
    }
    Ok(vent) -> {
      let revision = case stale {
        True -> vent.revision + 1
        False -> vent.revision
      }
      case stale {
        True -> {
          outcome(ledger.delete_observed(handle, id, revision))
          |> should.equal(Stale)
          #(opened, model)
        }
        False -> {
          outcome(ledger.delete_observed(handle, id, revision))
          |> should.equal(Done)
          #(opened, Model(..model, vents: dict.delete(model.vents, id)))
        }
      }
    }
  }
}

fn check(handle: storage.Storage, model: Model) -> Nil {
  let assert Ok(vents) = ledger.page(handle, 0, 200)
  list.map(vents, kept)
  |> should.equal(
    dict.to_list(model.vents) |> list.sort(fn(a, b) { int.compare(b.0, a.0) }),
  )
}

pub fn the_ledger_keeps_what_each_vent_and_decision_says_test() -> Nil {
  use ops <- albedo_property.run(
    60,
    qcheck.generic_list(op_generator(), qcheck.bounded_int(1, 20)),
  )
  let path = scratch.database()
  let #(opened, _) =
    list.fold(ops, #(open(path), Model(dict.new(), 1, [])), fn(state, op) {
      let #(opened, model) = step(state.0, path, state.1, op)
      check(opened.handle, model)
      #(opened, model)
    })
  assert store.close(opened.db) == Ok(Nil)
  scratch.remove_database(path)
}

/// A model cannot close a vent the user already resolved or dismissed.
pub fn a_model_resolution_leaves_the_users_decision_test() -> Nil {
  let path = scratch.database()
  let opened = open(path)
  list.each(
    [wire.PaperclipStatusResolved, wire.PaperclipStatusDismissed],
    fn(decided) {
      let assert Ok(vent) =
        ledger.create(
          opened.handle,
          "/work",
          wire.PaperclipTopicBug,
          "",
          "it hangs",
          "",
          None,
        )
      let assert Ok(vent) =
        ledger.patch(opened.handle, ledger.Vent(..vent, status: decided))
      outcome(ledger.resolve(opened.handle, vent.id, "fixed", "fixer"))
      |> should.equal(Refused)
      let assert Ok(after) = ledger.get(opened.handle, vent.id)
      #(after.status, after.resolution, after.resolved_by)
      |> should.equal(#(decided, "", None))
    },
  )
  assert store.close(opened.db) == Ok(Nil)
  scratch.remove_database(path)
}

fn call(
  opened: Open,
  method: String,
  args: List(#(String, dynamic.Dynamic)),
) -> Result(json.Json, #(String, String)) {
  rpc.handle(
    opened.handle,
    "/work",
    "s1",
    method,
    dynamic.properties(
      list.map(args, fn(pair) { #(dynamic.string(pair.0), pair.1) }),
    ),
  )
}

/// The Python tool's vent needs a known topic and a message, and leaves
/// nothing in the ledger when it is refused; its resolve closes the vent
/// with the note and the calling session.
pub fn the_tool_refuses_a_bad_vent_and_resolves_with_a_note_test() -> Nil {
  let path = scratch.database()
  let opened = open(path)
  let vent = fn(topic, message) {
    call(opened, "paperclips.vent", [
      #("topic", dynamic.string(topic)),
      #("message", dynamic.string(message)),
    ])
  }
  let assert Error(#("invalid", _)) = vent("gripes", "it hangs")
  let assert Error(#("invalid", _)) = vent("bug", "   ")
  ledger.list(opened.handle, 10) |> should.equal(Ok([]))
  let assert Ok(_) = vent("bug", "it hangs")
  let assert Ok([filed]) = ledger.list(opened.handle, 10)
  filed.session |> should.equal(Some("s1"))
  let resolve = fn(note) {
    call(opened, "paperclips.resolve", [
      #("id", dynamic.int(filed.id)),
      #("note", dynamic.string(note)),
    ])
  }
  let assert Error(#("invalid", _)) = resolve(" ")
  let assert Ok(_) = resolve("fixed the job state")
  let assert Error(#("invalid", _)) = resolve("again")
  let assert Ok(closed) = ledger.get(opened.handle, filed.id)
  #(closed.status, closed.resolution, closed.resolved_by)
  |> should.equal(#(
    wire.PaperclipStatusResolved,
    "fixed the job state",
    Some("s1"),
  ))
  assert store.close(opened.db) == Ok(Nil)
  scratch.remove_database(path)
}

/// A user's reply goes to the session that filed the vent, carrying the
/// reply, and a vent that records no session reports that nobody heard it.
pub fn a_reply_reaches_only_the_session_that_vented_test() -> Nil {
  let path = scratch.database()
  let opened = open(path)
  let posted = process.new_subject()
  let inbox =
    input.Inbox(..inbox.extension_inbox(), post: fn(_, item) {
      process.send(posted, item)
      Ok(True)
    })
  let file = fn(session) {
    let assert Ok(vent) =
      ledger.create(
        opened.handle,
        "/w",
        wire.PaperclipTopicBug,
        "",
        "it hangs",
        "",
        session,
      )
    vent
  }
  let filed = file(Some("filer"))
  let assert Ok(True) =
    notifications.reply(opened.handle, inbox, filed, "REPLY_TEXT")
  let assert Ok(note) = process.receive(posted, 0)
  assert note.to == "filer"
  assert string.contains(note.text, "REPLY_TEXT")
  let assert Error(_) =
    notifications.reply(opened.handle, inbox, file(None), "REPLY_TEXT")
  assert process.receive(posted, 0) == Error(Nil)
  assert store.close(opened.db) == Ok(Nil)
  scratch.remove_database(path)
}
