//// Session search and the children filter: text matches a working
//// directory's last segment rather than any ancestor, and `children` splits
//// roots from sessions with a parent. Transcript matches share the same page.

import albedo/records/storage/transcript/transcript_text
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/session/registry/session_collection
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import sqlight

fn filter(
  search: Option(String),
  children: Option(Bool),
) -> session_collection.Filter {
  session_collection.Filter(
    parent: None,
    family: None,
    started_by: None,
    workspace: None,
    search:,
    archived: None,
    acp: None,
    worktree: None,
    pinned: None,
    children:,
    empty: None,
    frequent: False,
    include_ids: None,
    exclude_ids: [],
  )
}

fn seed(ledger: store.Store, id: String, cwd: String) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO sessions(id,cwd,model,protocol,created_at,activity_at) VALUES(?,?,'test','chat',1,1)",
      [sqlight.text(id), sqlight.text(cwd)],
    )
  Nil
}

fn listed(
  ledger: store.Store,
  search: Option(String),
  children: Option(Bool),
) -> List(String) {
  let assert Ok(ids) = session_collection.ids(ledger, filter(search, children))
  list.sort(ids, string.compare)
}

pub fn search_matches_a_working_directorys_last_segment_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  seed(
    ledger,
    "root-proto",
    "/Users/dawn/.albedo/wt/tangled-ac1e677b/ts-sdk-proto",
  )
  seed(ledger, "root-sdk", "/Users/dawn/proj/ts-sdk")
  seed(ledger, "root-other", "/Users/dawn/proj/other")

  // A basename and a prefix of one, in any case.
  assert listed(ledger, Some("ts-sdk"), None) == ["root-proto", "root-sdk"]
  assert listed(ledger, Some("TS-SDK"), None) == ["root-proto", "root-sdk"]
  assert listed(ledger, Some("sdk"), None) == ["root-proto", "root-sdk"]
  // A substring inside the last segment, not its first characters.
  assert listed(ledger, Some("proto"), None) == ["root-proto"]
  // An ancestor directory alone is not the working directory's name.
  assert listed(ledger, Some("proj"), None) == []
  assert listed(ledger, Some("tangled"), None) == []

  assert store.close(ledger) == Ok(Nil)
}

pub fn the_children_filter_splits_roots_from_their_children_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  seed(ledger, "root", "/Users/dawn/proj/ts-sdk")
  seed(ledger, "child", "/Users/dawn/.albedo/wt/tangled-ac1e677b/ts-sdk-proto")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES('child','root','ts-sdk-dev',1,1)",
      [],
    )

  assert listed(ledger, None, None) == ["child", "root"]
  assert listed(ledger, None, Some(True)) == ["child"]
  assert listed(ledger, None, Some(False)) == ["root"]
  // The text search composes with it: the child is found by its directory.
  assert listed(ledger, Some("ts-sdk"), Some(True)) == ["child"]
  assert listed(ledger, Some("ts-sdk"), Some(False)) == ["root"]

  assert store.close(ledger) == Ok(Nil)
}

fn message(ledger: store.Store, session: String, text: String) -> Nil {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(session,payload,row_class) VALUES(?,?,'user')",
      [
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

pub fn transcript_search_confirms_rows_before_paginating_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = registry.initialise_core(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let assert Ok(_) = store_fixture.publish_defaults(ledger, [])
  seed(ledger, "a", "/tmp/other")
  seed(ledger, "b", "/tmp/other")
  seed(ledger, "c", "/tmp/duplicated reads")
  seed(ledger, "d", "/tmp/other")
  // Every trigram is present, but not the phrase.
  message(ledger, "a", "duplicated re and reads")
  // The newest excerpt must win even across payload batches.
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i < 65)
    INSERT INTO transcript(session,payload,row_class) SELECT 'b',?,'user' FROM n",
      [
        sqlight.blob(
          transcript_codec.pack(types.User("older duplicated reads")),
        ),
      ],
    )
  message(ledger, "b", "fix DUPLICATED READS for \"café\"")
  message(ledger, "c", "also duplicated reads")
  transcript_text.drain(ledger, fn() { True })
  message(ledger, "d", "pending duplicated reads")

  let wanted = filter(Some("duplicated reads"), None)
  let assert Ok(first) = session_collection.page(ledger, wanted, None, 1)
  let assert [hit] = first.items
  assert hit.info.id == "b"
  let assert Some(excerpt) = hit.search_match
  assert string.contains(excerpt, "fix DUPLICATED READS")
  let assert Some(_) = first.next
  let assert Ok(rest) = session_collection.page(ledger, wanted, first.next, 2)
  let assert [named, pending] = rest.items
  assert named.info.id == "c"
  assert named.search_match == None
  assert pending.info.id == "d"
  assert rest.next == None
  assert listed(ledger, wanted.search, None) == ["b", "c", "d"]
  assert listed(ledger, wanted.search, Some(True)) == []
  assert listed(ledger, Some("\"CAFÉ\""), None) == ["b"]
  assert listed(ledger, Some("fé"), None) == []
  assert store.close(ledger) == Ok(Nil)
}
