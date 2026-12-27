//// The worktree filter of `session/session_collection`, against a model of the
//// rule in docs/openapi.yaml: a session is in a worktree when its workspace is
//// a recorded checkout's workspace or inside its path, or under the managed
//// `wt/<repo>/<checkout>` layout after the record is gone. The pinned filter
//// combines with it.

import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/session/registry/session_collection.{type Filter}
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_property
import albedo_sdk/store
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

fn directory(root: String) -> Generator(String) {
  qcheck.generic_list(
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("ab"),
      qcheck.return("b"),
    ]),
    qcheck.bounded_int(1, 3),
  )
  |> qcheck.map(fn(parts) { root <> "/" <> string.join(parts, "/") })
}

fn inside(workspace: String, checkout: #(String, String)) -> Bool {
  workspace == checkout.0
  || workspace == checkout.1
  || string.starts_with(workspace, checkout.1 <> "/")
}

fn filter(
  worktree: option.Option(Bool),
  pinned: option.Option(Bool),
  empty: option.Option(Bool),
) -> Filter {
  session_collection.Filter(
    parent: None,
    family: None,
    started_by: None,
    workspace: None,
    search: None,
    archived: None,
    acp: None,
    worktree:,
    pinned:,
    children: None,
    empty:,
    frequent: False,
    include_ids: None,
    exclude_ids: [],
  )
}

pub fn the_worktree_filter_follows_the_checkouts_rule_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let base = worktree.base_dir()
  let workspace =
    qcheck.from_generators(directory("/wt"), [
      directory(base),
      directory(base <> "-other"),
      directory("host:" <> base),
    ])
  let result = {
    use #(checkouts, workspaces) <- albedo_property.run(
      100,
      qcheck.tuple2(
        qcheck.generic_list(
          qcheck.tuple2(directory("/wt"), directory("/wt")),
          qcheck.bounded_int(0, 3),
        ),
        qcheck.generic_list(
          qcheck.tuple2(workspace, qcheck.bool()),
          qcheck.bounded_int(1, 8),
        ),
      ),
    )
    let assert Ok(Nil) =
      store_fixture.write(ledger, "DELETE FROM worktrees", [])
    let assert Ok(Nil) = store_fixture.write(ledger, "DELETE FROM sessions", [])
    list.index_map(checkouts, fn(checkout, index) {
      let assert Ok(Nil) =
        store_fixture.write(
          ledger,
          "INSERT INTO worktrees(id,name,path,workspace,repo,origin,kind,created_at) VALUES(?,?,?,?,'/repo','/origin','git',1)",
          [
            sqlight.text("wt" <> int.to_string(index)),
            sqlight.text("wt"),
            sqlight.text(checkout.1),
            sqlight.text(checkout.0),
          ],
        )
    })
    list.index_map(workspaces, fn(workspace, index) {
      let assert Ok(Nil) =
        store_fixture.write(
          ledger,
          "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at,pinned) VALUES(?,?,'test','chat',1,1,?)",
          [
            sqlight.text("s" <> int.to_string(index)),
            sqlight.text(workspace.0),
            sqlight.bool(workspace.1),
          ],
        )
    })
    let sessions =
      list.index_map(workspaces, fn(workspace, index) {
        #("s" <> int.to_string(index), workspace.0, workspace.1)
      })
    let listed = fn(worktree, pinned) {
      let assert Ok(ids) =
        session_collection.ids(ledger, filter(worktree, pinned, None))
      list.sort(ids, string.compare)
    }
    let expected = fn(worktree, pinned) {
      expected_sessions(sessions, base, checkouts, worktree, pinned)
    }
    let choices = [None, Some(True), Some(False)]
    list.each(choices, fn(worktree) {
      list.each(choices, fn(pinned) {
        assert listed(worktree, pinned) == expected(worktree, pinned)
      })
    })
  }
  assert store.close(ledger) == Ok(Nil)
  result
}

fn expected_sessions(
  sessions: List(#(String, String, Bool)),
  base: String,
  checkouts: List(#(String, String)),
  worktree: option.Option(Bool),
  pinned: option.Option(Bool),
) -> List(String) {
  sessions
  |> list.filter(fn(session) {
    let managed_path = case string.split_once(session.1, base <> "/") {
      Ok(#("", path)) -> list.length(string.split(path, "/")) >= 2
      _ -> False
    }
    let in_worktree = managed_path || list.any(checkouts, inside(session.1, _))
    option.map(worktree, fn(wanted) { in_worktree == wanted })
    |> option.unwrap(True)
    && option.map(pinned, fn(wanted) { session.2 == wanted })
    |> option.unwrap(True)
  })
  |> list.map(fn(session) { session.0 })
  |> list.sort(string.compare)
}

pub fn the_empty_filter_uses_transcript_count_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at,transcript_count) VALUES('empty','/tmp','test','chat',1,1,0),('full','/tmp','test','chat',1,1,2),('legacy','/tmp','test','chat',1,1,NULL)",
      [],
    )
  let assert Ok(empty_ids) =
    session_collection.ids(ledger, filter(None, None, Some(True)))
  let assert Ok(nonempty_ids) =
    session_collection.ids(ledger, filter(None, None, Some(False)))
  assert list.sort(empty_ids, string.compare) == ["empty", "legacy"]
  assert list.sort(nonempty_ids, string.compare) == ["full"]
  assert store.close(ledger) == Ok(Nil)
}

/// A session's own list is its direct children and the peers it started, and
/// neither a grandchild nor another session's peer.
pub fn the_started_by_filter_lists_children_and_peers_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at,started_by) VALUES('lead','/tmp','test','chat',1,1,NULL),('child','/tmp','test','chat',2,2,NULL),('grandchild','/tmp','test','chat',3,3,NULL),('peer','/tmp','test','chat',4,4,'lead'),('stranger','/tmp','test','chat',5,5,'child')",
      [],
    )
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES('child','lead','child',1,2),('grandchild','child','grandchild',2,3)",
      [],
    )
  let started = fn(id) {
    let assert Ok(ids) =
      session_collection.ids(
        ledger,
        session_collection.Filter(
          ..filter(None, None, None),
          started_by: Some(id),
        ),
      )
    list.sort(ids, string.compare)
  }
  assert started("lead") == ["child", "peer"]
  assert started("child") == ["grandchild", "stranger"]
  assert started("peer") == []
  assert store.close(ledger) == Ok(Nil)
}
