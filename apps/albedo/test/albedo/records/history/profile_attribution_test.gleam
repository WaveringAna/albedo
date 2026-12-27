//// Transcript rows belong to the profile that wrote them, not to its name
//// (robot-docs/settings.md, "Profile renames"). A row keeps the name it was
//// written under, and the session's rename notes say which profile owns it
//// now, or that its profile is gone.

import albedo/records/history/conversation
import albedo/records/history/history
import albedo/records/history/profile_names
import albedo/records/storage/migrations/session_profiles
import albedo/runtime
import albedo/session/history/session_history
import albedo/session/registry
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck
import sqlight

fn with_ledger(body: fn(store.Store) -> Nil) -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  // The daemon's startup migration keeps the profiles each session's rows
  // came from.
  let assert Ok(_) = session_profiles.run(ledger)
  body(ledger)
  runtime.stop(host)
  scratch.remove_database(path)
}

/// A store in memory with the daemon's core schema, for the model's many
/// short runs.
fn with_memory_ledger(body: fn(store.Store) -> Nil) -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = session_profiles.run(ledger)
  body(ledger)
  runtime.stop(host)
}

fn create(ledger: store.Store, id: String, profile: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        "new session",
        "/tmp",
        profile,
        "model",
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
}

/// One row in `session` written by the profile then named `profile`.
fn write(ledger: store.Store, session: String, profile: String) -> Nil {
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      [types.User("row")],
      session_info.Idle,
      Some(profile),
    )
  Nil
}

/// The profile each of `session`'s rows belongs to now, oldest first.
fn owners(ledger: store.Store, session: String) -> List(String) {
  let assert Ok(renames) = profile_names.profile_renames(ledger, session)
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT seq,provider FROM transcript WHERE session=? ORDER BY seq",
      [sqlight.text(session)],
      {
        use seq <- decode.field(0, decode.int)
        use provider <- decode.field(1, decode.string)
        decode.success(#(seq, provider))
      },
    )
  list.map(rows, fn(row) { profile_names.renamed(renames, row.1, row.0) })
}

/// The tags a fork copies are the owners at the fork, read without notes.
fn forked(
  ledger: store.Store,
  session: String,
  branch: String,
) -> List(String) {
  let assert Ok([last]) =
    store_fixture.read(
      ledger,
      "SELECT MAX(seq) FROM transcript WHERE session=?",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  let assert Ok(_) = history.fork(ledger, [], session, branch, last)
  owners(ledger, branch)
}

const gone = profile_names.retired

/// Profile B is deleted by hand or by an older build, leaving its rows
/// tagged B, and A is renamed to B. B's rows stay off A.
pub fn a_deleted_profiles_rows_stay_off_a_profile_renamed_to_its_name_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "old", "B")
  write(ledger, "old", "B")
  create(ledger, "kept", "A")
  write(ledger, "kept", "A")
  let assert Ok(_) = profile_names.rename_provider(ledger, "A", "B")
  write(ledger, "kept", "B")
  write(ledger, "old", "B")
  assert owners(ledger, "old") == [gone, "B"]
  assert owners(ledger, "kept") == ["B", "B"]
  assert forked(ledger, "old", "old-fork") == [gone, "B"]
}

/// A deleted profile's rows stay off a new profile that takes its name.
pub fn a_deleted_profiles_rows_stay_off_a_profile_created_with_its_name_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "session", "B")
  write(ledger, "session", "B")
  let assert Ok(_) = profile_names.retire_provider(ledger, "B")
  write(ledger, "session", "B")
  assert owners(ledger, "session") == [gone, "B"]
}

/// Rows a rename gave to a profile go with it when it is deleted, and the
/// next profile to take either name gets none of them.
pub fn a_renamed_then_deleted_profile_leaves_its_rows_to_no_one_test() -> Nil {
  use ledger <- with_ledger
  create(ledger, "session", "A")
  write(ledger, "session", "A")
  let assert Ok(_) = profile_names.rename_provider(ledger, "A", "B")
  write(ledger, "session", "B")
  let assert Ok(_) = profile_names.retire_provider(ledger, "B")
  let assert Ok(_) = profile_names.rename_provider(ledger, "C", "A")
  assert owners(ledger, "session") == [gone, gone]
}

/// A loaded session follows the same changes in memory as storage notes.
pub fn a_loaded_session_reads_rows_as_storage_does_test() -> Nil {
  let rename = [#("A", "B")]
  assert list.map(["A", "B", "C"], session_history.row_profile(rename, _))
    == ["B", gone, "C"]
  let delete = [#("B", gone)]
  assert list.map(["A", "B"], session_history.row_profile(delete, _))
    == ["A", gone]
}

// ---- the reference model -------------------------------------------------------

type Op {
  Create(name: String)
  Delete(name: String)
  /// The profile is removed by hand or by an older build: nothing retires
  /// its rows.
  DeleteByHand(name: String)
  Rename(from: String, to: String)
  /// A row in session `session`, written by its profile.
  Write(session: Int)
  /// Session `session` moves to the profile named `name`.
  Switch(session: Int, name: String)
  /// Session `session` forks into a new session.
  Fork(session: Int)
}

fn op() -> qcheck.Generator(Op) {
  let name =
    qcheck.from_generators(qcheck.return("A"), [
      qcheck.return("B"),
      qcheck.return("C"),
    ])
  let session = qcheck.bounded_int(0, 2)
  qcheck.from_weighted_generators(#(3, qcheck.map(name, Create)), [
    #(1, qcheck.map(name, Delete)),
    #(2, qcheck.map(name, DeleteByHand)),
    #(5, qcheck.map2(name, name, Rename)),
    #(4, qcheck.map(session, Write)),
    #(2, qcheck.map2(session, name, Switch)),
    #(1, qcheck.map(session, Fork)),
  ])
}

/// Profiles by name, each an identity; sessions by index, each with the
/// identity it runs on (if any) and its rows' identities, oldest first; and
/// the profiles a hand deletion removed, by the name their rows still read
/// under: nothing told the store they are gone. A profile created under such
/// a name would take those rows, which nothing can tell apart, so the model
/// creates none there; a rename onto one retires them.
type Model {
  Model(
    next: Int,
    profiles: List(#(String, Int)),
    sessions: List(#(String, Option(Int), List(Int))),
    ghosts: List(#(String, Int)),
  )
}

fn name_of(model: Model, identity: Int) -> String {
  list.find(list.append(model.profiles, model.ghosts), fn(profile) {
    profile.1 == identity
  })
  |> result.map(fn(profile) { profile.0 })
  |> result.unwrap(gone)
}

/// The name a session writes under: only a live profile's.
fn live_name(model: Model, identity: Int) -> Result(String, Nil) {
  list.find(model.profiles, fn(profile) { profile.1 == identity })
  |> result.map(fn(profile) { profile.0 })
}

fn session_at(
  model: Model,
  index: Int,
) -> Result(#(String, Option(Int), List(Int)), Nil) {
  list.drop(model.sessions, index) |> list.first
}

fn replace_session(
  model: Model,
  index: Int,
  session: #(String, Option(Int), List(Int)),
) -> Model {
  Model(
    ..model,
    sessions: list.index_map(model.sessions, fn(one, at) {
      case at == index {
        True -> session
        False -> one
      }
    }),
  )
}

fn without(
  profiles: List(#(String, Int)),
  name: String,
) -> List(#(String, Int)) {
  list.filter(profiles, fn(profile) { profile.0 != name })
}

fn apply(ledger: store.Store, model: Model, op: Op) -> Model {
  case op {
    Create(name) -> create_step(model, name)
    Delete(name) -> delete_step(ledger, model, name)
    DeleteByHand(name) -> delete_by_hand_step(model, name)
    Rename(from, to) -> rename_step(ledger, model, from, to)
    Write(index) -> write_step(ledger, model, index)
    Switch(index, name) -> switch_step(model, index, name)
    Fork(index) -> fork_step(ledger, model, index)
  }
}

fn create_step(model: Model, name: String) -> Model {
  case
    list.key_find(model.profiles, name),
    list.key_find(model.ghosts, name) |> result.is_ok
  {
    Ok(_), _ | _, True -> model
    Error(Nil), False ->
      Model(..model, next: model.next + 1, profiles: [
        #(name, model.next),
        ..model.profiles
      ])
  }
}

fn delete_step(ledger: store.Store, model: Model, name: String) -> Model {
  case list.key_find(model.profiles, name) {
    Error(Nil) -> model
    Ok(_) -> {
      let assert Ok(_) = profile_names.retire_provider(ledger, name)
      Model(..model, profiles: without(model.profiles, name))
    }
  }
}

fn delete_by_hand_step(model: Model, name: String) -> Model {
  case list.key_find(model.profiles, name) {
    Error(Nil) -> model
    Ok(identity) ->
      Model(..model, profiles: without(model.profiles, name), ghosts: [
        #(name, identity),
        ..model.ghosts
      ])
  }
}

fn switch_step(model: Model, index: Int, name: String) -> Model {
  case session_at(model, index), list.key_find(model.profiles, name) {
    Ok(#(id, _, rows)), Ok(identity) ->
      replace_session(model, index, #(id, Some(identity), rows))
    _, _ -> model
  }
}

fn rename_step(
  ledger: store.Store,
  model: Model,
  from: String,
  to: String,
) -> Model {
  case list.key_find(model.profiles, from), list.key_find(model.profiles, to) {
    Ok(identity), Error(Nil) -> {
      let assert Ok(_) = profile_names.rename_provider(ledger, from, to)
      Model(
        ..model,
        profiles: [#(to, identity), ..without(model.profiles, from)],
        ghosts: without(model.ghosts, to),
      )
    }
    _, _ -> model
  }
}

fn write_step(ledger: store.Store, model: Model, index: Int) -> Model {
  case session_at(model, index) {
    Ok(#(id, Some(identity), rows)) ->
      case live_name(model, identity) {
        Error(Nil) -> model
        Ok(name) -> {
          write(ledger, id, name)
          replace_session(model, index, #(
            id,
            Some(identity),
            list.append(rows, [identity]),
          ))
        }
      }
    _ -> model
  }
}

fn fork_step(ledger: store.Store, model: Model, index: Int) -> Model {
  case session_at(model, index) {
    Ok(#(id, identity, rows)) if rows != [] -> {
      let branch = id <> "-" <> int.to_string(list.length(model.sessions))
      let assert Ok([last]) =
        store_fixture.read(
          ledger,
          "SELECT MAX(seq) FROM transcript WHERE session=?",
          [sqlight.text(id)],
          decode.field(0, decode.int, decode.success),
        )
      let assert Ok(_) = history.fork(ledger, [], id, branch, last)
      Model(
        ..model,
        sessions: list.append(model.sessions, [#(branch, identity, rows)]),
      )
    }
    _ -> model
  }
}

/// Every row of every session belongs to the profile that wrote it, under
/// that profile's name now, or to no profile once it is gone, through any
/// run of creates, deletes, renames onto free names (including deleted
/// ones), switches and forks.
pub fn rows_follow_the_profile_that_wrote_them_test_() -> albedo_property.Timed {
  use <- albedo_property.within(240)
  let ops = qcheck.generic_list(op(), qcheck.bounded_int(0, 25))
  albedo_property.run(400, ops, fn(ops) {
    use ledger <- with_memory_ledger
    let sessions = ["s0", "s1", "s2"]
    list.each(sessions, fn(id) { create(ledger, id, "A") })
    // Every session starts on profile A.
    let model =
      Model(
        1,
        [#("A", 0)],
        list.map(sessions, fn(id) { #(id, Some(0), []) }),
        [],
      )
    let model =
      list.fold(ops, model, fn(model, op) { apply(ledger, model, op) })
    list.each(model.sessions, fn(session) {
      let #(id, _, rows) = session
      assert owners(ledger, id) == list.map(rows, name_of(model, _))
    })
  })
}
