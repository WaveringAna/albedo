//// The work ledger's scoping and revisions, against a model.
////
//// Defects: an item read, changed, deleted, or used as a parent from
//// another workspace; an edit at a stale revision that lands; an item with
//// sub-items deleted; deleting a session that drops items assigned to
//// another session or leaves them under a vanished parent; and two edits at
//// one revision that both win. Generated operation sequences over two
//// workspaces and three sessions, with ids that are reused, missing, and
//// foreign, run against the ledger on an in-memory store and against a
//// dict, which must agree after every step.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_ext_work/generated/sql/ledger_sql
import albedo_ext_work/ledger as work
import albedo_ext_work/rpc
import albedo_property
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire.{Keep}
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import qcheck.{type Generator}

const workspaces = ["/a", "/b"]

const sessions = ["s1", "s2", "s3"]

type Op {
  Create(workspace: Int, parent: Option(Int), session: Option(Int))
  Edit(workspace: Int, item: Int, stale: Bool, group: List(String))
  Delete(workspace: Int, item: Int, stale: Bool)
  Get(workspace: Int, item: Int)
  ForgetSession(session: Int)
}

type Entry {
  Entry(
    workspace: String,
    parent: Option(Int),
    sessions: List(String),
    revision: Int,
    title: String,
  )
}

fn op() -> Generator(Op) {
  let ws = qcheck.bounded_int(0, 1)
  let item = qcheck.bounded_int(1, 8)
  // Parents are mostly the first few items, owned by a session, so children
  // of another session's items are common.
  let parent =
    qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
      #(2, qcheck.map(qcheck.bounded_int(1, 3), Some)),
    ])
  let owner =
    qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
      #(3, qcheck.map(qcheck.bounded_int(0, 1), Some)),
    ])
  let group =
    qcheck.generic_list(
      qcheck.map(qcheck.bounded_int(0, 2), at(sessions, _)),
      qcheck.bounded_int(0, 5),
    )
  qcheck.from_weighted_generators(#(4, qcheck.map3(ws, parent, owner, Create)), [
    #(4, qcheck.map4(ws, item, qcheck.bool(), group, Edit)),
    #(2, qcheck.map3(ws, item, qcheck.bool(), Delete)),
    #(1, qcheck.map2(ws, item, Get)),
    #(2, qcheck.map(qcheck.bounded_int(0, 2), ForgetSession)),
  ])
}

fn at(items: List(String), index: Int) -> String {
  let assert Ok(value) = list.drop(items, index) |> list.first
  value
}

fn visible(model: Dict(Int, Entry), workspace: String, id: Int) -> Bool {
  case dict.get(model, id) {
    Ok(entry) -> entry.workspace == workspace
    Error(Nil) -> False
  }
}

fn apply(
  scope: storage.Storage,
  ledger: store.Store,
  model: Dict(Int, Entry),
  op: Op,
  step: Int,
) -> Dict(Int, Entry) {
  case op {
    Create(w, parent, session) ->
      create_step(scope, model, step, w, parent, session)
    Edit(w, id, stale, group) ->
      edit_step(scope, model, step, w, id, stale, group)
    Delete(w, id, stale) -> delete_step(scope, model, w, id, stale)
    Get(w, id) -> {
      let workspace = at(workspaces, w)
      case work.get(scope, worktree.origins(), workspace, id) {
        Ok(_) -> must(visible(model, workspace, id))
        Error(work.NotFound) -> must(!visible(model, workspace, id))
        Error(_) -> panic as "get failed"
      }
      model
    }
    ForgetSession(s) -> forget_session_step(ledger, model, s)
  }
}

fn create_step(
  scope: storage.Storage,
  model: Dict(Int, Entry),
  step: Int,
  w: Int,
  parent: Option(Int),
  session: Option(Int),
) -> Dict(Int, Entry) {
  let workspace = at(workspaces, w)
  let owner = option.map(session, at(sessions, _))
  let result =
    work.create_assigned(
      scope,
      worktree.origins(),
      workspace,
      "item " <> int.to_string(step),
      "",
      parent,
      owner,
      None,
    )
  case parent {
    Some(p) ->
      case visible(model, workspace, p) {
        False -> {
          // A parent from another workspace, or none, is refused.
          assert result == Error(work.NotFound)
          model
        }
        True -> created(model, result, workspace, parent, owner, step)
      }
    None -> created(model, result, workspace, None, owner, step)
  }
}

fn edit_step(
  scope: storage.Storage,
  model: Dict(Int, Entry),
  step: Int,
  w: Int,
  id: Int,
  stale: Bool,
  group: List(String),
) -> Dict(Int, Entry) {
  let workspace = at(workspaces, w)
  case dict.get(model, id), visible(model, workspace, id) {
    Ok(entry), True -> {
      let assert Ok(current) =
        work.get(scope, worktree.origins(), workspace, id)
      let revision = case stale {
        True -> current.revision - 1
        False -> current.revision
      }
      let title = "edit " <> int.to_string(step)
      let result =
        work.update(
          scope,
          worktree.origins(),
          workspace,
          work.Item(..work.assign(current, group, Keep), title:, revision:),
        )
      case stale {
        True -> {
          assert result == Error(work.Conflict)
          model
        }
        False -> {
          let assert Ok(_) = result
          dict.insert(
            model,
            id,
            Entry(
              ..entry,
              revision: entry.revision + 1,
              title:,
              sessions: list.unique(group),
            ),
          )
        }
      }
    }
    _, _ -> {
      // Unknown here: reading it fails, and nothing changes.
      assert work.get(scope, worktree.origins(), workspace, id)
        == Error(work.NotFound)
      model
    }
  }
}

fn delete_step(
  scope: storage.Storage,
  model: Dict(Int, Entry),
  w: Int,
  id: Int,
  stale: Bool,
) -> Dict(Int, Entry) {
  let workspace = at(workspaces, w)
  let revision = case dict.get(model, id) {
    Ok(entry) if stale -> entry.revision - 1
    Ok(entry) -> entry.revision
    Error(Nil) -> 1
  }
  let result = work.delete(scope, worktree.origins(), workspace, id, revision)
  let has_children =
    dict.values(model) |> list.any(fn(entry) { entry.parent == Some(id) })
  case visible(model, workspace, id), has_children, stale {
    False, _, _ -> {
      assert result == Error(work.NotFound)
      model
    }
    True, True, _ -> {
      let assert Error(work.Invalid(_)) = result
      model
    }
    True, False, True -> {
      assert result == Error(work.Conflict)
      model
    }
    True, False, False -> {
      let assert Ok(_) = result
      dict.delete(model, id)
    }
  }
}

fn forget_session_step(
  ledger: store.Store,
  model: Dict(Int, Entry),
  s: Int,
) -> Dict(Int, Entry) {
  let session = at(sessions, s)
  let assert Ok(Nil) = store.query(ledger, work.forget_session(_, session))
  let gone =
    dict.filter(model, fn(_, entry) { entry.sessions == [session] })
    |> dict.keys
  model
  |> dict.drop(gone)
  |> dict.map_values(fn(_, entry) {
    let parent = case list.contains(gone, option.unwrap(entry.parent, 0)) {
      True -> None
      False -> entry.parent
    }
    let remaining = list.filter(entry.sessions, fn(id) { id != session })
    case parent == entry.parent && remaining == entry.sessions {
      True -> entry
      False ->
        Entry(
          ..entry,
          parent:,
          sessions: remaining,
          revision: entry.revision + 1,
        )
    }
  })
}

fn created(
  model: Dict(Int, Entry),
  result: Result(work.Item, work.Error),
  workspace: String,
  parent: Option(Int),
  session: Option(String),
  step: Int,
) -> Dict(Int, Entry) {
  let assert Ok(item) = result
  dict.insert(
    model,
    item.id,
    Entry(
      workspace,
      parent,
      option.values([session]),
      item.revision,
      "item " <> int.to_string(step),
    ),
  )
}

fn check(scope: storage.Storage, model: Dict(Int, Entry)) -> Nil {
  list.each(workspaces, fn(workspace) {
    let assert Ok(items) =
      work.list(scope, worktree.origins(), workspace, 0, 200)
    let listed =
      list.map(items, fn(item) {
        #(
          item.id,
          Entry(
            workspace,
            item.parent,
            item.sessions,
            item.revision,
            item.title,
          ),
        )
      })
    let expected =
      dict.to_list(model)
      |> list.filter(fn(pair) { { pair.1 }.workspace == workspace })
      |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
    assert listed == expected
  })
}

fn fixture() -> #(store.Store, storage.Storage) {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let scope = storage.new(ledger, "work", work.tables)
  let assert Ok(_) = storage.query(scope, ledger_sql.initialise_schema)
  #(ledger, scope)
}

pub fn the_ledger_matches_a_model_across_workspaces_and_sessions_test() -> Nil {
  let generator = qcheck.generic_list(op(), qcheck.bounded_int(0, 40))
  use ops <- albedo_property.run(150, generator)
  let #(ledger, scope) = fixture()
  let _ =
    list.index_fold(ops, dict.new(), fn(model, op, step) {
      let model = apply(scope, ledger, model, op, step)
      check(scope, model)
      model
    })
  assert store.close(ledger) == Ok(Nil)
}

/// Two writes at one revision force the race a sequence cannot: exactly one
/// wins.
pub fn only_one_concurrent_edit_wins_test() -> Nil {
  let #(ledger, scope) = fixture()
  let assert Ok(item) =
    work.create(scope, worktree.origins(), "/cwd", "original", "", None)
  let reply = process.new_subject()
  list.each(["human", "agent"], fn(title) {
    process.spawn_unlinked(fn() {
      process.send(
        reply,
        work.update(
          scope,
          worktree.origins(),
          "/cwd",
          work.Item(..item, title:),
        ),
      )
    })
  })
  let assert Ok(a) = process.receive(reply, 5000)
  let assert Ok(b) = process.receive(reply, 5000)
  let wins = list.count([a, b], fn(result) { result != Error(work.Conflict) })
  assert wins == 1
  assert store.close(ledger) == Ok(Nil)
}

fn must(holds: Bool) -> Nil {
  assert holds
}

/// Deleting a session keeps the items assigned to another session, freed
/// from a parent that went with it.
pub fn forgetting_a_session_keeps_another_sessions_child_test() -> Nil {
  let #(ledger, scope) = fixture()
  let origins = worktree.origins()
  let assert Ok(parent) =
    work.create_assigned(
      scope,
      origins,
      "/a",
      "parent",
      "",
      None,
      Some("s1"),
      None,
    )
  let assert Ok(child) =
    work.create_assigned(
      scope,
      origins,
      "/a",
      "child",
      "",
      Some(parent.id),
      Some("s1"),
      Some("run"),
    )
  let args =
    dynamic.properties([
      #(dynamic.string("id"), dynamic.int(child.id)),
      #(dynamic.string("revision"), dynamic.int(child.revision)),
      #(
        dynamic.string("sessions"),
        dynamic.list(list.map(["s2", "s1", "s2"], dynamic.string)),
      ),
    ])
  let assert Ok(_) = rpc.handle(scope, origins, "/a", "work.update", args)
  let assert Ok(group) = work.get(scope, origins, "/a", child.id)
  assert group.sessions == ["s1", "s2"]
  assert group.run == Some("run")
  assert work.assign(group, ["s2"], Keep).run == None
  let assert Ok(Nil) = store.query(ledger, work.forget_session(_, "s1"))
  let assert Ok([kept]) = work.list(scope, origins, "/a", 0, 200)
  assert kept.id == child.id
  assert kept.parent == None
  assert kept.sessions == ["s2"]
  assert kept.run == None
  assert kept.revision == group.revision + 1
  let assert Ok(Nil) = store.query(ledger, work.forget_session(_, "s2"))
  assert work.get(scope, origins, "/a", child.id) == Error(work.NotFound)
  assert store.close(ledger) == Ok(Nil)
}

pub fn failed_link_insert_rolls_back_the_whole_reassignment_test() -> Nil {
  let #(ledger, scope) = fixture()
  let origins = worktree.origins()
  let assert Ok(item) = work.create(scope, origins, "/a", "item", "", None)
  let assert Ok(group) =
    work.update(scope, origins, "/a", work.assign(item, sessions, Keep))
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "CREATE TRIGGER fail_link BEFORE INSERT ON work_sessions BEGIN SELECT RAISE(FAIL, 'link failed'); END",
      [],
    )
  let replacement = work.assign(group, ["s2", "s3"], Keep)
  let assert Error(work.Storage(_)) =
    work.update(scope, origins, "/a", replacement)
  assert work.get(scope, origins, "/a", item.id) == Ok(group)
  assert store.close(ledger) == Ok(Nil)
}
