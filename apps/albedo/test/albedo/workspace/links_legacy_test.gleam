//// Older daemons stored managed worktree paths as explicit link members.
//// Startup replaces each with its origin when that keeps every group's peer
//// relationships, and records a conflict, keeping the rows, when two groups
//// would claim one origin with different peers (robot-docs/workspaces.md,
//// "Linked workspaces"). A defect here silently links or unlinks
//// workspaces. The model is the peer relation over origins, computed from
//// the stored rows before and after, over small generated homes where
//// origins, their worktrees, and groups overlap often.

import albedo/records/history/conversation
import albedo/runtime
import albedo_ext_links/ledger
import albedo_ext_links/legacy
import albedo_property
import albedo_sdk/storage
import albedo_sdk/worktree
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/order
import gleam/set.{type Set}
import gleam/string
import qcheck.{type Generator}
import sqlight

type Home {
  Home(worktrees: Dict(String, String), rows: List(#(String, Int, String)))
}

pub fn reconcile_keeps_every_peer_relationship_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger_store = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger_store)
  let handle = storage.host(ledger_store)
  let assert Ok(_) = ledger.initialise(handle)
  use home <- albedo_property.run(300, home())
  let origins = origins(home.worktrees)
  // The store runs the SQL; the checks run here, so a failure leaves the
  // store up for shrinking.
  let #(before, after, recorded, again, rows_again, recorded_again) =
    storage.query(handle, fn(db) {
      let assert Ok(_) =
        albedo_sqlite.exec(
          "DELETE FROM workspace_links; DELETE FROM link_migration_conflicts",
          on: db,
        )
      list.each(home.rows, fn(row) {
        let assert Ok(_) =
          albedo_sqlite.run(
            "INSERT INTO workspace_links(workspace,grp,linked_at) VALUES(?,?,?)",
            on: db,
            with: [sqlight.text(row.0), sqlight.int(row.1), sqlight.text(row.2)],
          )
      })
      let before = rows(db)
      let _ = legacy.reconcile(db, origins)
      let after = rows(db)
      let recorded = conflicts(db)
      let again = legacy.reconcile(db, origins)
      #(before, after, recorded, again, rows(db), conflicts(db))
    })
  // The peer relation over origins is unchanged.
  assert pairs(after, home.worktrees) == pairs(before, home.worktrees)
  // A managed path stays only as a recorded conflict, with its origin.
  list.each(after, fn(row) {
    let origin = origin_of(home.worktrees, row.0)
    case origin == row.0 {
      True -> Nil
      False -> {
        assert dict.get(recorded, row.0) == Ok(origin)
        Nil
      }
    }
  })
  // A recorded conflict keeps its group's stored rows as they were.
  list.each(dict.keys(recorded), fn(alias) {
    let assert Ok(row) = list.find(before, fn(row) { row.0 == alias })
    let group = list.filter(before, fn(other) { other.1 == row.1 })
    assert list.all(group, list.contains(after, _))
  })
  // A second pass changes nothing.
  assert again == Ok(0)
  assert rows_again == after
  assert recorded_again == recorded
}

/// Two shapes found by hand: a worktree row beside its origin's own
/// singleton row merges into one group, and two groups that each hold a
/// worktree of one origin with different peers conflict.
pub fn singleton_origins_merge_and_rival_groups_conflict_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger_store = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger_store)
  let handle = storage.host(ledger_store)
  let assert Ok(_) = ledger.initialise(handle)
  let worktrees = dict.from_list([#("/o-wt1", "/o"), #("/o-wt2", "/o")])
  let origins = origins(worktrees)
  let #(first, merged, second, conflicted) =
    storage.query(handle, fn(db) {
      let insert = fn(workspace, group) {
        let assert Ok(_) =
          albedo_sqlite.run(
            "INSERT INTO workspace_links(workspace,grp,linked_at) VALUES(?,?,'t')",
            on: db,
            with: [sqlight.text(workspace), sqlight.int(group)],
          )
        Nil
      }
      insert("/o", 1)
      insert("/o-wt1", 2)
      insert("/p", 2)
      let first = legacy.reconcile(db, origins)
      let merged = list.map(rows(db), fn(row) { #(row.0, row.1) })
      insert("/o-wt2", 3)
      insert("/q", 3)
      let second = legacy.reconcile(db, origins)
      #(first, merged, second, dict.keys(conflicts(db)))
    })
  assert first == Ok(1)
  assert merged == [#("/o", 2), #("/p", 2)]
  assert second == Ok(0)
  assert conflicted == ["/o-wt2"]
}

fn rows(db: sqlight.Connection) -> List(#(String, Int, String)) {
  let assert Ok(rows) =
    albedo_sqlite.rows(
      "SELECT workspace,grp,linked_at FROM workspace_links ORDER BY workspace",
      on: db,
      with: [],
      expecting: {
        use workspace <- decode.field(0, decode.string)
        use group <- decode.field(1, decode.int)
        use linked_at <- decode.field(2, decode.string)
        decode.success(#(workspace, group, linked_at))
      },
    )
  rows
}

fn conflicts(db: sqlight.Connection) -> Dict(String, String) {
  let assert Ok(rows) =
    albedo_sqlite.rows(
      "SELECT workspace,origin FROM link_migration_conflicts",
      on: db,
      with: [],
      expecting: {
        use workspace <- decode.field(0, decode.string)
        use origin <- decode.field(1, decode.string)
        decode.success(#(workspace, origin))
      },
    )
  dict.from_list(rows)
}

/// Unordered pairs of distinct origins that share a stored group.
fn pairs(
  rows: List(#(String, Int, String)),
  worktrees: Dict(String, String),
) -> Set(#(String, String)) {
  rows
  |> list.group(fn(row) { row.1 })
  |> dict.values
  |> list.flat_map(fn(group) {
    let origins =
      list.map(group, fn(row) { origin_of(worktrees, row.0) }) |> list.unique
    list.flat_map(origins, fn(a) {
      list.filter_map(origins, fn(b) {
        case string.compare(a, b) {
          order.Lt -> Ok(#(a, b))
          _ -> Error(Nil)
        }
      })
    })
  })
  |> set.from_list
}

fn origin_of(worktrees: Dict(String, String), workspace: String) -> String {
  case dict.get(worktrees, workspace) {
    Ok(origin) -> origin
    Error(Nil) -> workspace
  }
}

fn origins(worktrees: Dict(String, String)) -> worktree.Origins {
  worktree.Origins(
    origin: fn(_db, workspace) { origin_of(worktrees, workspace) },
    made_from: fn(_db, origin) {
      dict.to_list(worktrees)
      |> list.filter(fn(entry) { entry.1 == origin })
      |> list.map(fn(entry) { entry.0 })
      |> list.sort(string.compare)
    },
  )
}

/// Origins `/a`..`/c`, each with up to two worktrees, plain workspaces
/// `/p` and `/q`; each workspace is in one of three groups or none.
fn home() -> Generator(Home) {
  let origins = ["/a", "/b", "/c"]
  use counts <- qcheck.bind(qcheck.fixed_length_list_from(
    qcheck.bounded_int(0, 2),
    3,
  ))
  let worktrees =
    list.zip(origins, counts)
    |> list.flat_map(fn(entry) {
      list.take([1, 2], entry.1)
      |> list.map(fn(n) { #(entry.0 <> "-wt" <> int.to_string(n), entry.0) })
    })
  let workspaces =
    list.flatten([origins, ["/p", "/q"], list.map(worktrees, fn(w) { w.0 })])
  use groups <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.tuple2(
      qcheck.option_from(qcheck.bounded_int(1, 3)),
      one_of(["t1", "t2", "t3"]),
    ),
    list.length(workspaces),
  ))
  let rows =
    list.zip(workspaces, groups)
    |> list.filter_map(fn(entry) {
      let #(workspace, #(group, linked_at)) = entry
      case group {
        Some(group) -> Ok(#(workspace, group, linked_at))
        None -> Error(Nil)
      }
    })
  Home(dict.from_list(worktrees), rows)
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
