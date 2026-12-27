//// Link groups change only through conditional merges and unlinks
//// (robot-docs/workspaces.md, "Linked workspaces"). A merge joins both
//// workspaces' groups, an unlink removes one member and dissolves a group
//// left alone, a workspace cannot link with itself or a member, and a
//// validator read before any change to that workspace's group is refused.
//// A defect here links the wrong workspaces or lets a stale edit through.
//// The model is a partition of four workspaces and, for each, how many
//// times its group has changed.

import albedo/records/history/conversation
import albedo/runtime
import albedo_ext_links/ledger.{AlreadyLinked, Changed, MemberNotLinked}
import albedo_property
import albedo_sdk/storage
import albedo_sdk/worktree
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/list
import gleam/set.{type Set}
import qcheck.{type Generator}

type Op {
  /// Merge workspace `a` with `b`, each with a validator read now, or the
  /// one read at that workspace's previous `Look`.
  Merge(a: Int, b: Int, stale_a: Bool, stale_b: Bool)
  Unlink(workspace: Int, member: Int, stale: Bool)
  /// Read a workspace's validator, to use later as a stale one.
  Look(workspace: Int)
}

type Model {
  Model(
    /// Each workspace's group, itself included: just itself when unlinked.
    groups: Dict(String, Set(String)),
    /// How many times each workspace's group has changed.
    changes: Dict(String, Int),
    /// A validator per workspace and the change count it was read at.
    seen: Dict(String, #(String, Int)),
  )
}

const workspaces = ["/p", "/q", "/r", "/s"]

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn merges_and_unlinks_follow_the_partition_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger_store = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger_store)
  let handle = storage.host(ledger_store)
  let assert Ok(_) = ledger.initialise(handle)
  let origins = worktree.no_origins()
  use ops <- albedo_property.run(
    200,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 25)),
  )
  let _ =
    storage.query(handle, fn(db) {
      albedo_sqlite.exec(
        "DELETE FROM workspace_links; DELETE FROM link_revisions",
        on: db,
      )
    })
  let empty =
    Model(
      dict.from_list(list.map(workspaces, fn(w) { #(w, set.from_list([w])) })),
      dict.from_list(list.map(workspaces, fn(w) { #(w, 0) })),
      dict.new(),
    )
  let _ =
    list.fold(ops, empty, fn(model, op) {
      let model = step(handle, origins, model, op)
      assert stored_groups(handle) == model.groups
      model
    })
  Nil
}

fn step(
  handle: storage.Storage,
  origins: worktree.Origins,
  model: Model,
  op: Op,
) -> Model {
  case op {
    Look(workspace:) -> {
      let w = name(workspace)
      Model(
        ..model,
        seen: dict.insert(model.seen, w, #(
          validator(handle, origins, w),
          count(model, w),
        )),
      )
    }
    Merge(a:, b:, stale_a:, stale_b:) -> {
      let a = name(a)
      let b = name(b)
      let #(etag_a, fresh_a) = observed(handle, origins, model, a, stale_a)
      let #(etag_b, fresh_b) = observed(handle, origins, model, b, stale_b)
      let got = ledger.merge(handle, origins, a, etag_a, b, etag_b)
      let together = set.contains(group(model, a), b)
      case fresh_a && fresh_b, together, got {
        False, _, Error(Changed) -> model
        True, True, Error(AlreadyLinked) -> model
        True, False, Ok(_) -> {
          regroup(model, [set.union(group(model, a), group(model, b))])
        }
        _, _, _ -> panic as "merge answered differently from the model"
      }
    }
    Unlink(workspace:, member:, stale:) -> {
      let w = name(workspace)
      let m = name(member)
      let #(etag, fresh) = observed(handle, origins, model, w, stale)
      let got = ledger.unlink(handle, origins, w, etag, m)
      let group = group(model, w)
      let linked = set.size(group) > 1 && set.contains(group, m)
      case fresh, linked, got {
        False, _, Error(Changed) -> model
        True, False, Error(MemberNotLinked) -> model
        True, True, Ok(_) ->
          regroup(model, [set.delete(group, m), set.from_list([m])])
        _, _, _ -> panic as "unlink answered differently from the model"
      }
    }
  }
}

/// Gives each workspace in `groups` that group, counting a change for each
/// workspace whose group differs. A group of one is an unlinked workspace.
fn regroup(model: Model, groups: List(Set(String))) -> Model {
  list.fold(groups, model, fn(model, new) {
    set.fold(new, model, fn(model, w) {
      case group(model, w) == new {
        True -> model
        False ->
          Model(
            ..model,
            groups: dict.insert(model.groups, w, new),
            changes: dict.insert(model.changes, w, count(model, w) + 1),
          )
      }
    })
  })
}

fn observed(
  handle: storage.Storage,
  origins: worktree.Origins,
  model: Model,
  w: String,
  stale: Bool,
) -> #(String, Bool) {
  case stale, dict.get(model.seen, w) {
    True, Ok(#(etag, at)) -> #(etag, at == count(model, w))
    _, _ -> #(validator(handle, origins, w), True)
  }
}

fn validator(
  handle: storage.Storage,
  origins: worktree.Origins,
  w: String,
) -> String {
  let assert Ok(group) = ledger.read(handle, origins, w)
  ledger.etag(group)
}

/// Each workspace's group as the table stores it.
fn stored_groups(handle: storage.Storage) -> Dict(String, Set(String)) {
  let assert Ok(rows) =
    storage.query(handle, fn(db) {
      albedo_sqlite.rows(
        "SELECT workspace,grp FROM workspace_links",
        on: db,
        with: [],
        expecting: {
          use workspace <- decode.field(0, decode.string)
          use group <- decode.field(1, decode.int)
          decode.success(#(workspace, group))
        },
      )
    })
  // A group of one is an unlinked workspace, which has no row.
  assert list.all(rows, fn(row) {
    list.count(rows, fn(other) { other.1 == row.1 }) > 1
  })
  list.map(workspaces, fn(w) {
    let members = case list.key_find(rows, w) {
      Error(Nil) -> [w]
      Ok(group) ->
        list.filter(rows, fn(row) { row.1 == group })
        |> list.map(fn(row) { row.0 })
    }
    #(w, set.from_list(members))
  })
  |> dict.from_list
}

fn group(model: Model, w: String) -> Set(String) {
  let assert Ok(group) = dict.get(model.groups, w)
  group
}

fn count(model: Model, w: String) -> Int {
  case dict.get(model.changes, w) {
    Ok(n) -> n
    Error(Nil) -> 0
  }
}

fn name(index: Int) -> String {
  let assert Ok(w) = list.drop(workspaces, index % 4) |> list.first
  w
}

fn op() -> Generator(Op) {
  let w = qcheck.bounded_int(0, 3)
  let stale =
    qcheck.from_weighted_generators(#(3, qcheck.return(False)), [
      #(1, qcheck.return(True)),
    ])
  qcheck.from_weighted_generators(#(4, qcheck.map4(w, w, stale, stale, Merge)), [
    #(3, qcheck.map3(w, w, stale, Unlink)),
    #(2, qcheck.map(w, Look)),
  ])
}
