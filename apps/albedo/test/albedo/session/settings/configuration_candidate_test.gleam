//// A session's configuration edit is one conditional candidate
//// (`session.change_configuration`, the configuration PATCH with If-Match).
////
//// The contract (docs/http-sessions.md, robot-docs/session.md): an edit
//// names the revision it read; a stale one changes nothing and is
//// `ConfigurationChanged` (412); a refused edit changes nothing, even when
//// the refusal comes after the session row was written (a pin moved before
//// a session that is not pinned); an accepted edit applies every field and
//// moves the revision once; of several writers that read the same
//// revision, exactly one wins.
////
//// Defects: a refused candidate that leaves its name, pin or archive
//// saved; two writers that both win; a stale edit applied. Generated
//// histories mix fields that always validate (name, pin, archive) with
//// ones the provider catalog may refuse (model, effort) and pin moves that
//// fail inside the commit, and some steps send two or three edits at once
//// from separate processes. The oracle does not restate the catalog's
//// effort rules: it requires all or nothing, and a result only where the
//// contract fixes one.

import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

type Edit {
  Edit(
    stale: Bool,
    name: Option(String),
    pinned: Option(Bool),
    archived: Option(Bool),
    model: Option(String),
    effort: Option(String),
    /// Some(None): last among the pinned. Some(Some(_)): before a session
    /// that is never pinned.
    pin_before: Option(Option(String)),
  )
}

type Op {
  One(Edit)
  /// Two or three edits of the current revision, sent at once.
  Race(names: List(String))
}

fn catalog() -> h.Catalog {
  h.Catalog(
    [
      #("first", [types.Low, types.High]),
      #("second", [types.Medium, types.High]),
      #("third", [types.Low, types.Medium]),
    ],
    Some("high"),
  )
}

fn maybe(generator: Generator(a)) -> Generator(Option(a)) {
  qcheck.from_weighted_generators(#(1, qcheck.map(generator, Some)), [
    #(1, qcheck.return(None)),
  ])
}

fn name() -> Generator(String) {
  qcheck.from_generators(qcheck.return("north"), [
    qcheck.return("south"),
    qcheck.return("  spaced   out  "),
  ])
}

fn edit() -> Generator(Edit) {
  use stale <- qcheck.bind(
    qcheck.from_weighted_generators(#(1, qcheck.return(True)), [
      #(5, qcheck.return(False)),
    ]),
  )
  use #(name, pinned, archived) <- qcheck.bind(qcheck.tuple3(
    maybe(name()),
    maybe(qcheck.bool()),
    maybe(qcheck.bool()),
  ))
  use #(model, effort, pin_before) <- qcheck.map(qcheck.tuple3(
    qcheck.from_weighted_generators(#(3, qcheck.return(None)), [
      #(
        2,
        qcheck.map(
          qcheck.from_generators(qcheck.return("first"), [
            qcheck.return("second"),
            qcheck.return("third"),
          ]),
          Some,
        ),
      ),
    ]),
    qcheck.from_weighted_generators(#(3, qcheck.return(None)), [
      #(
        2,
        qcheck.map(
          qcheck.from_generators(qcheck.return("low"), [
            qcheck.return("medium"),
            qcheck.return("high"),
            qcheck.return("inherit"),
            qcheck.return("unsupported-effort"),
          ]),
          Some,
        ),
      ),
    ]),
    qcheck.from_weighted_generators(#(4, qcheck.return(None)), [
      #(1, qcheck.return(Some(None))),
      #(1, qcheck.return(Some(Some("never-pinned")))),
    ]),
  ))
  Edit(stale, name, pinned, archived, model, effort, pin_before)
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(#(6, qcheck.map(edit(), One)), [
    #(
      1,
      qcheck.map(qcheck.bounded_int(2, 3), fn(count) {
        list.take(["racer 1", "racer 2", "racer 3"], count)
      })
        |> qcheck.map(Race),
    ),
  ])
}

pub fn an_edit_is_all_or_nothing_and_one_writer_wins_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let harness = h.start_with_catalog([], [], catalog())
  use history <- albedo_property.run(
    60,
    albedo_property.sequence([#(1, op())], 1, 16),
  )
  list.each(history, step(harness, _))
}

fn step(harness: h.Harness, op: Op) -> Nil {
  let before = configuration(harness)
  case op {
    One(edit) -> {
      let got = change(harness, before, edit)
      let after = configuration(harness)
      let what = string.inspect(edit) <> " answered " <> string.inspect(got)
      case got {
        Ok(_) -> {
          assert !must_fail(edit, before) as what
          assert after.revision == before.revision + 1 as what
          assert applied(before, edit, after) as what
        }
        Error(reason) -> {
          assert !must_succeed(edit) as what
          assert after == before as what
          assert !edit.stale || reason == refusal.ConfigurationChanged as what
        }
      }
    }
    Race(names) -> race_changes(harness, before, names)
  }
}

fn race_changes(
  harness: h.Harness,
  before: config.Configuration,
  names: List(String),
) -> Nil {
  let answers = process.new_subject()
  list.each(names, fn(name) {
    let racer =
      Edit(
        stale: False,
        name: Some(name),
        pinned: None,
        archived: None,
        model: None,
        effort: None,
        pin_before: None,
      )
    process.spawn(fn() {
      process.send(answers, #(name, change(harness, before, racer)))
    })
  })
  let outcomes =
    list.map(names, fn(_) {
      let assert Ok(outcome) = process.receive(answers, 30_000)
      outcome
    })
  let winners =
    list.filter_map(outcomes, fn(outcome) {
      case outcome.1 {
        Ok(_) -> Ok(outcome.0)
        Error(reason) -> {
          assert reason == refusal.ConfigurationChanged
            as string.inspect(outcomes)
          Error(Nil)
        }
      }
    })
  let after = configuration(harness)
  let assert [winner] = winners as string.inspect(outcomes)
  assert after.name == Some(winner)
  assert after.revision == before.revision + 1
}

/// Fields the contract always accepts on a current revision.
fn must_succeed(edit: Edit) -> Bool {
  !edit.stale
  && edit.model == None
  && edit.effort == None
  && edit.pin_before == None
}

fn must_fail(edit: Edit, before: config.Configuration) -> Bool {
  let pinned = option.unwrap(edit.pinned, before.preferences.pinned)
  edit.stale
  || case edit.pin_before {
    None -> False
    Some(Some(_)) -> True
    Some(None) -> !pinned
  }
}

/// Every field the edit names is saved, and the rest kept.
fn applied(
  before: config.Configuration,
  edit: Edit,
  after: config.Configuration,
) -> Bool {
  let name = case edit.name {
    Some(name) -> config.clean_name(name)
    None -> before.name
  }
  let pinned = option.unwrap(edit.pinned, before.preferences.pinned)
  after.name == name
  && after.preferences.pinned == pinned
  && { after.preferences.pin_order != None } == pinned
  && after.preferences.archived
  == option.unwrap(edit.archived, before.preferences.archived)
  && after.model == option.unwrap(edit.model, before.model)
  && after.effort == option.or(edit.effort, before.effort)
  && after.workspace == before.workspace
  && after.preferences.opens == before.preferences.opens
}

fn change(
  harness: h.Harness,
  read: config.Configuration,
  edit: Edit,
) -> Result(Nil, refusal.Refusal) {
  let revision = case edit.stale {
    True -> read.revision - 1
    False -> read.revision
  }
  session.change_configuration(
    harness.session,
    config.Version(revision, read.family.revision),
    config.Patch(
      name: option.map(edit.name, Some),
      provider_profile: None,
      model: edit.model,
      effort: option.map(edit.effort, Some),
      tier: None,
      fast: None,
      cyber_access: None,
      context_window: None,
      pinned: edit.pinned,
      archived: edit.archived,
      pin_before: edit.pin_before,
      selection: config.SelectionPatch(None, None, None, None),
      catalog_revision: None,
      prompts: None,
      assistant_name: None,
      live_output: None,
    ),
    None,
  )
  |> result.map(fn(_) { Nil })
}

fn configuration(harness: h.Harness) -> config.Configuration {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  captured.configuration
}
