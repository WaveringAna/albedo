//// Owner declarations read back through each owner's own reader: rows
//// exported from one store are applied to another at offsets this test
//// picks, above rows the target already holds. E2E cannot choose the
//// target's offsets or seed rows below them, so it cannot show that a
//// shifted id or transcript sequence still resolves where its owner looks.

import albedo_ext_artifacts/generated/sql/ledger_sql as artifacts_sql
import albedo_ext_hooks/extension as hooks_extension
import albedo_ext_hooks/generated/sql/session_sql as hooks_sql
import albedo_ext_hooks/session as hooks_session
import albedo_ext_paperclips/generated/sql/ledger_sql as paperclips_sql
import albedo_ext_schedule/generated/sql/ledger_sql as schedule_sql
import albedo_ext_work/generated/sql/ledger_sql as work_sql
import albedo_sdk/session_info

import albedo/kernel/cell_storage
import albedo/kernel/journal as cells
import albedo/records/history/conversation
import albedo/records/transfer/codec
import albedo/records/transfer/moves
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_ext_artifacts/ledger as artifacts
import albedo_ext_artifacts/transfer as artifacts_transfer
import albedo_ext_lcm/transfer as lcm_transfer
import albedo_ext_memory/extension as memory
import albedo_ext_memory/files as memory_files
import albedo_ext_paperclips/ledger as paperclips
import albedo_ext_paperclips/transfer as paperclips_transfer
import albedo_ext_schedule/extension as schedule
import albedo_ext_schedule/ledger as schedules
import albedo_ext_schedule/transfer as schedule_transfer
import albedo_ext_work/ledger as work
import albedo_ext_work/transfer as work_transfer
import albedo_lcm/graph
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/transcript_codec
import albedo_sdk/transfer
import albedo_wire.{Set}
import albedo_wire/paperclips as wire
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

const source_workspace = "/source/workspace"

const destination = "/destination/workspace"

/// Every transcript seq moves by this much, and every owner rowid by `rows`.
const seqs = 100

const rows = 50

fn offset(sequence: transfer.Sequence) -> Int {
  case sequence {
    transfer.Transcript -> seqs
    transfer.RowId(_) -> rows
  }
}

/// A store with the core tables, the owners' tables, and one session per
/// `#(id, cwd)`.
fn ledger(
  owners: List(fn(store.Store) -> Result(Nil, String)),
  sessions: List(#(String, String)),
) -> #(runtime.Runtime, store.Store) {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = moves.initialise(ledger)
  list.each(owners, fn(initialise) {
    let assert Ok(_) = initialise(ledger)
  })
  list.each(sessions, fn(session) {
    let assert Ok(_) =
      conversation.create(
        ledger,
        session_info.Info(
          session.0,
          "fixture",
          session.1,
          "fixture",
          "fixture",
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
  })
  #(host, ledger)
}

fn exec(ledger: store.Store, sql: String, args: List(sqlight.Value)) -> Nil {
  let assert Ok(_) = store_fixture.write(ledger, sql, args)
  Nil
}

fn row(ledger: store.Store, session: String, seq: Int, text: String) -> Nil {
  exec(
    ledger,
    "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
    [
      sqlight.int(seq),
      sqlight.text(session),
      sqlight.blob(transcript_codec.pack(types.User(text))),
    ],
  )
}

/// Moves session `moved`'s rows of `tables`, in order, from `source` to
/// `target` through the codec and the activation's segment import.
fn carry(
  source: store.Store,
  target: store.Store,
  adapters: List(transfer.Adapter),
  tables: List(String),
) -> Nil {
  list.each(tables, fn(name) {
    let assert Ok(#(owner, table)) =
      list.find_map(adapters, fn(adapter) {
        list.find(adapter.tables, fn(table) { table.name == name })
        |> result.map(fn(table) { #(adapter.name, table) })
      })
    let path = scratch(".seg")
    let assert Ok(segment) =
      store.query(source, fn(db) {
        codec.export(
          table,
          owner,
          db,
          ["moved"],
          source_workspace,
          [],
          path,
          1_073_741_824,
        )
      })
    let assert Ok(_) =
      store.query(target, fn(db) {
        transfers.apply_segment(
          db,
          adapters,
          path,
          segment,
          offset,
          source_workspace,
          destination,
        )
      })
    delete(path)
  })
}

fn scratch(suffix: String) -> String {
  "/tmp/albedo-transfer-owners-" <> int.to_string(unique()) <> suffix
}

/// Two leaves under one parent, a published frontier and one pending memory.
fn graph_fixture(ledger: store.Store, session: String) -> Nil {
  let session = [sqlight.text(session)]
  exec(
    ledger,
    "INSERT INTO lcm_compaction_node(id,session,depth,first_seq,last_seq,summary,cut_off) VALUES(1,?1,0,1,2,'first leaf',0),(2,?1,0,3,4,'second leaf',0),(3,?1,1,1,4,'parent',1)",
    session,
  )
  exec(
    ledger,
    "INSERT INTO lcm_compaction_edge(child,parent,position) VALUES(1,3,0),(2,3,1)",
    [],
  )
  exec(
    ledger,
    "INSERT INTO lcm_compaction_state(session,last_seq) VALUES(?1,4)",
    session,
  )
  exec(
    ledger,
    "INSERT INTO lcm_pending_memory(id,session,first_seq,last_seq,summary) VALUES(1,?1,3,4,'pending')",
    session,
  )
}

pub fn lcm_nodes_expand_their_shifted_rows_test() -> Nil {
  let #(source_host, source) =
    ledger([fn(ledger) { graph.initialise(lcm_storage(ledger)) }], [
      #("moved", source_workspace),
    ])
  let #(target_host, target) =
    ledger([fn(ledger) { graph.initialise(lcm_storage(ledger)) }], [
      #("resident", destination),
    ])
  list.each([1, 2, 3, 4], fn(seq) {
    row(source, "moved", seq, "moved row " <> int.to_string(seq))
  })
  list.each([1, 2, 3, 4], fn(seq) { row(target, "resident", seq, "resident") })
  graph_fixture(source, "moved")
  graph_fixture(target, "resident")
  carry(source, target, [core_transfer.adapter(), lcm_transfer.adapter()], [
    "sessions",
    "transcript",
    "lcm_compaction_state",
    "lcm_compaction_node",
    "lcm_compaction_edge",
    "lcm_pending_memory",
  ])

  graph.node(lcm_storage(target), "moved", 53)
  |> should.equal(Ok(Some(graph.Node(53, 1, 101, 104, "parent", True, None))))
  let assert Ok(shifted) = graph.child_nodes(lcm_storage(target), 53)
  list.map(shifted, fn(child) { child.id }) |> should.equal([51, 52])
  let assert Ok(original) = graph.child_nodes(lcm_storage(target), 3)
  list.map(original, fn(child) { child.id }) |> should.equal([1, 2])
  // A grep match names the frontier node covering it: the parent.
  graph.covering_nodes(lcm_storage(target), "moved", [101, 104, 4])
  |> should.equal(Ok(dict.from_list([#(101, 53), #(104, 53)])))
  graph.last_seq(lcm_storage(target), "moved") |> should.equal(Ok(104))
  graph.pending(lcm_storage(target), "moved")
  |> should.equal(Ok([graph.Pending(51, 103, 104, "pending", False, None)]))
  // lcm.expand reads the node's range from the transcript.
  let assert Ok(snapshot) = history.snapshot(storage.host(target), "moved")
  let assert Ok(#(page, _, _)) =
    tool.source_page(
      storage.host(target),
      snapshot,
      101,
      104,
      "source",
      0,
      8000,
    )
  should.be_true(string.contains(page, "moved row 1"))
  should.be_true(string.contains(page, "moved row 4"))
  should.be_false(string.contains(page, "resident"))
  runtime.stop(source_host)
  runtime.stop(target_host)
}

pub fn schedules_answer_by_shifted_id_and_wait_while_importing_test() -> Nil {
  let #(source_host, source) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            schedule_storage(ledger),
            schedule_sql.initialise_schema,
          )
        },
      ],
      [
        #("moved", source_workspace),
      ],
    )
  let #(target_host, target) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            schedule_storage(ledger),
            schedule_sql.initialise_schema,
          )
        },
      ],
      [
        #("resident", destination),
      ],
    )
  let assert Ok(_) =
    schedules.save(
      schedule_storage(target),
      "resident",
      None,
      "once",
      "resident",
      0,
      None,
    )
  let assert Ok(_) =
    schedules.save(
      schedule_storage(target),
      "resident",
      None,
      "once",
      "resident",
      0,
      None,
    )
  let assert Ok(job) =
    schedules.save(
      schedule_storage(source),
      "moved",
      None,
      "once",
      "moved prompt",
      0,
      None,
    )
  job.id |> should.equal(1)
  carry(source, target, [core_transfer.adapter(), schedule_transfer.adapter()], [
    "sessions",
    "schedules",
  ])

  let assert Ok(moved) = schedules.get(schedule_storage(target), "moved", 51)
  moved.prompt |> should.equal("moved prompt")
  let due = fn() {
    let assert Ok(jobs) = schedules.due(schedule_storage(target), 9_999_999_999)
    list.map(jobs, fn(job) { job.id }) |> list.sort(int.compare)
  }
  exec(target, "UPDATE sessions SET stage='importing' WHERE id='moved'", [])
  due() |> should.equal([1, 2])
  exec(target, "UPDATE sessions SET stage='idle' WHERE id='moved'", [])
  due() |> should.equal([1, 2, 51])
  runtime.stop(source_host)
  runtime.stop(target_host)
}

pub fn work_items_keep_their_parent_in_the_destination_test() -> Nil {
  let initialise = fn(ledger) {
    storage.query(work_storage(ledger), work_sql.initialise_schema)
  }
  let #(source_host, source) = ledger([initialise], [])
  let #(target_host, target) = ledger([initialise], [])
  list.each(["one", "two", "three"], fn(title) {
    let assert Ok(_) =
      work.create(
        work_storage(target),
        worktree.origins(),
        destination,
        title,
        "",
        None,
      )
  })
  let assert Ok(parent) =
    work.create(
      work_storage(source),
      worktree.origins(),
      source_workspace,
      "parent",
      "",
      None,
    )
  let assert Ok(child) =
    work.create(
      work_storage(source),
      worktree.origins(),
      source_workspace,
      "child",
      "",
      Some(parent.id),
    )
  let sessions = ["moved", "elsewhere", "another"]
  let assert Ok(_) =
    work.update(
      work_storage(source),
      worktree.origins(),
      source_workspace,
      work.assign(child, sessions, Set("run")),
    )
  carry(source, target, [work_transfer.adapter()], work.tables)

  let target = work_storage(target)
  let assert Ok(child) = work.get(target, worktree.origins(), destination, 52)
  child.title |> should.equal("child")
  child.sessions |> should.equal(sessions)
  child.run |> should.equal(Some("run"))
  child.parent |> should.equal(Some(51))
  child.workspace |> should.equal(destination)
  let assert Ok(parent) = work.get(target, worktree.origins(), destination, 51)
  parent.title |> should.equal("parent")
  let assert Ok(resident) = work.get(target, worktree.origins(), destination, 1)
  resident.title |> should.equal("one")
  runtime.stop(source_host)
  runtime.stop(target_host)
}

fn schedule_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "schedule", schedule.tables)
}

fn work_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "work", work.tables)
}

pub fn vents_answer_by_shifted_id_test() -> Nil {
  let #(source_host, source) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            paperclips_storage(ledger),
            paperclips_sql.initialise_schema,
          )
        },
      ],
      [],
    )
  let #(target_host, target) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            paperclips_storage(ledger),
            paperclips_sql.initialise_schema,
          )
        },
      ],
      [],
    )
  list.each(["first", "second"], fn(message) {
    let assert Ok(_) =
      paperclips.create(
        paperclips_storage(target),
        destination,
        wire.PaperclipTopicOther,
        "",
        message,
        "",
        None,
      )
  })
  let assert Ok(_) =
    paperclips.create(
      paperclips_storage(source),
      source_workspace,
      wire.PaperclipTopicBug,
      "",
      "moved vent",
      "",
      Some("moved"),
    )
  carry(source, target, [paperclips_transfer.adapter()], ["paperclips"])

  let assert Ok(vent) = paperclips.get(paperclips_storage(target), 51)
  vent.message |> should.equal("moved vent")
  vent.cwd |> should.equal(destination)
  vent.session |> should.equal(Some("moved"))
  runtime.stop(source_host)
  runtime.stop(target_host)
}

fn page_fixture(
  ledger: store.Store,
  id: String,
  session: String,
  workspace: String,
) -> Nil {
  let hash = artifacts.hash(<<"hello">>)
  exec(
    ledger,
    "INSERT INTO artifacts(id,key,session,workspace,title,version,created_at,updated_at) VALUES(?,?,?,?,'page',1,1,1)",
    [
      sqlight.text(id),
      sqlight.text(id),
      sqlight.text(session),
      sqlight.text(workspace),
    ],
  )
  exec(
    ledger,
    "INSERT INTO artifact_versions(artifact,version,entry,manifest,bytes,cell,created_at) VALUES(?,1,'index.html',?,5,NULL,1)",
    [
      sqlight.text(id),
      sqlight.text("{\"index.html\":{\"hash\":\"" <> hash <> "\",\"size\":5}}"),
    ],
  )
  exec(
    ledger,
    "INSERT OR IGNORE INTO artifact_files(hash,size,data) VALUES(?,5,?)",
    [sqlight.text(hash), sqlight.blob(<<"hello">>)],
  )
  list.each(["first", "second"], fn(message) {
    exec(
      ledger,
      "INSERT INTO artifact_errors(artifact,version,at,message,source,line,column,stack) VALUES(?,1,1,?,'',0,0,'')",
      [sqlight.text(id), sqlight.text(id <> " " <> message)],
    )
  })
}

pub fn artifacts_keep_shared_files_and_failure_order_test() -> Nil {
  let #(source_host, source) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            artifacts_storage(ledger),
            artifacts_sql.initialise_schema,
          )
        },
      ],
      [
        #("moved", source_workspace),
      ],
    )
  let #(target_host, target) =
    ledger(
      [
        fn(ledger) {
          storage.query(
            artifacts_storage(ledger),
            artifacts_sql.initialise_schema,
          )
        },
      ],
      [
        #("resident", destination),
      ],
    )
  page_fixture(source, "moved-page", "moved", source_workspace)
  page_fixture(target, "resident-page", "resident", destination)
  carry(source, target, [artifacts_transfer.adapter()], [
    "artifacts",
    "artifact_versions",
    "artifact_files",
    "artifact_state",
    "artifact_errors",
  ])

  let assert Ok(page) = artifacts.get(artifacts_storage(target), "moved-page")
  page.workspace |> should.equal(destination)
  let assert Ok(failures) =
    artifacts.failures(artifacts_storage(target), "moved-page")
  list.map(failures, fn(failure) { failure.message })
  |> should.equal(["moved-page first", "moved-page second"])
  artifacts.data(artifacts_storage(target), artifacts.hash(<<"hello">>))
  |> should.equal(Ok(<<"hello">>))
  let assert Ok(failures) =
    artifacts.failures(artifacts_storage(target), "resident-page")
  list.length(failures) |> should.equal(2)
  runtime.stop(source_host)
  runtime.stop(target_host)
}

/// A finished cell's payload naming one stored image, as `pack_cell` writes it.
fn cell_payload(hash: String) -> BitArray {
  let image = #(
    atom.create("image"),
    "image/png",
    #(atom.create("stored_data"), hash, 4),
    1,
    1,
    4,
  )
  term_to_binary(#(
    1,
    Ok(#(atom.create("outcome"), "", "ok", "", None, False, [image], [], None)),
  ))
}

/// Core collects the images moved kernel cells name, since the journal is
/// its own, and only the moved sessions' cells.
pub fn the_export_names_only_the_moved_sessions_cell_images_test() -> Nil {
  let #(host, source) =
    ledger([fn(db) { cells.initialise(storage.host(db)) }], [
      #("moved", source_workspace),
      #("other", "/x"),
    ])
  list.each(
    [#("a", "moved", "moved-hash"), #("b", "other", "other-hash")],
    fn(cell) {
      exec(
        source,
        "INSERT INTO cells(id,session,source,status,payload) VALUES(?,?,'print()','finished',?)",
        [
          sqlight.text(cell.0),
          sqlight.text(cell.1),
          sqlight.blob(cell_payload(cell.2)),
        ],
      )
    },
  )
  store.query(source, cell_storage.export_image_hashes(_, ["moved"]))
  |> should.equal(Ok(["moved-hash"]))
  exec(source, "DROP TABLE cells", [])
  store.query(source, cell_storage.export_image_hashes(_, ["moved"]))
  |> should.equal(Ok([]))
  exec(source, "CREATE TABLE cells(session TEXT)", [])
  store.query(source, cell_storage.export_image_hashes(_, ["moved"]))
  |> should.be_error
  runtime.stop(host)
}

pub fn memory_installs_into_the_destination_once_test() -> Nil {
  let n = int.to_string(unique())
  let from = "transfer-owners-source-" <> n
  let to = "transfer-owners-destination-" <> n
  let assert Ok(_) = save_memory(from, "a note that moves")
  let assert Ok(adapter) =
    extension.transfers([memory.extension()])
    |> list.find(fn(adapter) { adapter.name == "memory" })
  let assert Ok(carried) =
    adapter.files(transfer.Scope(settings.home(), ["moved"], from))
  let staged =
    list.map(carried, fn(file) {
      let assert transfer.Contents(name, bytes) = file
      let path = scratch(".memory")
      write_file(path, bytes)
      transfer.Staged(name, path)
    })
  let install = fn() {
    adapter.install(
      transfer.Scope(settings.home(), ["moved"], to),
      transfer.Origin("origin-daemon", "transfer-" <> n, from),
      staged,
    )
  }
  install() |> should.equal(Ok([]))
  let assert Ok(first) = memory.export_snapshot(to)
  install() |> should.equal(Ok([]))
  memory.export_snapshot(to) |> should.equal(Ok(first))
  let assert Ok(text) = list.key_find(first.files, "memory.md")
  should.be_true(string.contains(text, "a note that moves"))
  list.each(staged, fn(file) { delete(file.path) })
  list.each([from, to], fn(workspace) {
    delete_tree(memory_files.directory(workspace))
  })
}

@external(erlang, "erlang", "term_to_binary")
fn term_to_binary(term: a) -> BitArray

fn unique() -> Int {
  unique_integer([atom.create("positive")])
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer(options: List(atom.Atom)) -> Int

@external(erlang, "file", "delete")
fn delete(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn delete_tree(path: String) -> Dynamic

fn save_memory(workspace: String, text: String) -> Result(String, String) {
  memory_files.save(workspace, text)
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn paperclips_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "paperclips", paperclips.tables)
}

fn artifacts_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "artifacts", artifacts.tables)
}

pub fn session_hooks_move_with_their_session_test() -> Nil {
  let initialise = fn(ledger) {
    storage.query(hooks_storage(ledger), hooks_sql.initialise_schema)
  }
  let #(source_host, source) =
    ledger([initialise], [#("moved", source_workspace), #("other", "/x")])
  let #(target_host, target) =
    ledger([initialise], [#("resident", destination)])
  let assert Ok(_) =
    storage.writing(hooks_storage(source), hooks_sql.set(
      db: _,
      session: "moved",
      name: "guard",
      event: "PreToolUse",
      matcher: "Write",
      source: "def guard(event): return None",
    ))
  let assert Ok(_) =
    storage.writing(hooks_storage(source), hooks_sql.set(
      db: _,
      session: "other",
      name: "stay",
      event: "PreToolUse",
      matcher: "",
      source: "def stay(event): return None",
    ))
  let adapters = [
    core_transfer.adapter(),
    ..extension.transfers([hooks_extension.extension()])
  ]
  carry(source, target, adapters, ["sessions", "session_hooks"])

  hooks_session.for_event(hooks_storage(target), "moved", "PreToolUse")
  |> should.equal(
    Ok([
      hooks_session.Hook(
        "guard",
        "PreToolUse",
        "Write",
        "def guard(event): return None",
      ),
    ]),
  )
  hooks_session.for_event(hooks_storage(target), "other", "PreToolUse")
  |> should.equal(Ok([]))
  runtime.stop(source_host)
  runtime.stop(target_host)
}

fn hooks_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "hooks", hooks_session.tables)
}

fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}
