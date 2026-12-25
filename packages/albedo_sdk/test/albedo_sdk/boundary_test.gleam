import albedo_bytes/digest
import albedo_bytes/ids
import albedo_http/route
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/capability
import albedo_sdk/command
import albedo_sdk/compaction
import albedo_sdk/core_tables
import albedo_sdk/credentials
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/hosts
import albedo_sdk/images
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/key_environment
import albedo_sdk/links
import albedo_sdk/location
import albedo_sdk/migration
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_control
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/table_fixture
import albedo_sdk/transcript_codec
import albedo_sdk/transfer
import albedo_sdk/web_search
import albedo_sdk/worktree
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist
import qcheck
import sqlight

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

fn test_store() -> store.Store {
  test_store_at(":memory:", test_tables())
}

fn test_tables() -> core_tables.Tables {
  core_tables.Tables(
    ..table_fixture.tables(),
    images: core_tables.Images(
      payload: fn(db, hash) {
        albedo_sqlite.rows(
          "SELECT data FROM images WHERE hash = ?1",
          on: db,
          with: [sqlight.text(hash)],
          expecting: decode.at([0], decode.bit_array)
            |> decode.map(core_tables.Bytes),
        )
        |> result.map(list.first)
        |> result.map(option.from_result)
      },
      insert: fn(db, blobs) {
        list.try_each(blobs, fn(blob) {
          let #(hash, b64) = blob
          let assert Ok(raw) = bit_array.base64_decode(b64)
          albedo_sqlite.run(
            "INSERT OR IGNORE INTO images(hash, data) VALUES(?1, ?2)",
            on: db,
            with: [sqlight.text(hash), sqlight.blob(raw)],
          )
        })
      },
    ),
  )
}

fn test_store_at(path: String, tables: core_tables.Tables) -> store.Store {
  let assert Ok(ledger) =
    store.start(
      path,
      fn(db) {
        albedo_sqlite.exec(
          "CREATE TABLE IF NOT EXISTS images(hash TEXT PRIMARY KEY, data BLOB);",
          on: db,
        )
      },
      tables,
    )
  ledger
}

fn dummy_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(False) },
    post_in: fn(_, _) { Ok(False) },
    post_image_event_in: fn(_, _) { Ok(False) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn dummy_selection() -> selection.Selection {
  selection.Selection(
    enabled_by_default: fn(_) { False },
    session_allows: fn(_, _, _) { False },
    raised_caps: fn() { [] },
    raise_cap: fn(_, _) { Ok(Nil) },
  )
}

pub fn images_insert_validates_digests_base64_and_host_handle_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let declared = storage.declare(storage.new(ledger, "ext", []), [])
  albedo_property.run(
    60,
    qcheck.string_from(qcheck.printable_ascii_codepoint()),
    fn(suffix) {
      let raw = bit_array.from_string("img:" <> suffix)
      let b64 = bit_array.base64_encode(raw, True)
      let hash = digest.hex(digest.sha256(<<b64:utf8>>))

      // Valid blob inserts on Host handle and reads back through reader/bytes.
      let assert Ok(Nil) =
        storage.query(host, fn(db) { images.insert(host, db, [#(hash, b64)]) })
      let assert Ok(stored_b64) = images.reader(host)(hash)
      assert stored_b64 == b64
      let assert Ok(image) =
        types.image("image/png", b64, 1, 1, bit_array.byte_size(raw))
      let assert Ok(decoded) = images.bytes(host, image)
      assert decoded == raw

      // Extension handle cannot call host-only images.insert.
      let assert Error(_) =
        storage.query(declared, fn(db) {
          images.insert(declared, db, [#(hash, b64)])
        })

      // Invalid hash length, uppercase hex, non-hex char, and hash mismatch fail.
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(string.drop_end(hash, 1), b64)])
        })
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(string.uppercase(hash), b64)])
        })
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#("z" <> string.drop_start(hash, 1), b64)])
        })
      let other_b64 = bit_array.base64_encode(<<"other":utf8>>, True)
      let other_hash = digest.hex(digest.sha256(<<other_b64:utf8>>))
      let assert Error(_) =
        storage.query(host, fn(db) {
          images.insert(host, db, [#(other_hash, b64)])
        })

      assert_invalid_image_encodings(host, b64)
      Nil
    },
  )
  assert store.close(ledger) == Ok(Nil)
}

fn assert_invalid_image_encodings(host: storage.Storage, b64: String) -> Nil {
  // Empty, invalid base64, and non-canonical (whitespace or unpadded) payloads fail.
  let assert Error(_) =
    storage.query(host, fn(db) {
      images.insert(host, db, [
        #(digest.hex(digest.sha256(<<>>)), ""),
      ])
    })
  let bad_b64 = "not!base64!"
  let assert Error(_) =
    storage.query(host, fn(db) {
      images.insert(host, db, [
        #(digest.hex(digest.sha256(<<bad_b64:utf8>>)), bad_b64),
      ])
    })
  let padded_b64 = bit_array.base64_encode(<<"x":utf8>>, False)
  let assert Error(_) =
    storage.query(host, fn(db) {
      images.insert(host, db, [
        #(digest.hex(digest.sha256(<<padded_b64:utf8>>)), padded_b64),
      ])
    })
  let spaced_b64 = b64 <> "\n"
  let assert Error(_) =
    storage.query(host, fn(db) {
      images.insert(host, db, [
        #(digest.hex(digest.sha256(<<spaced_b64:utf8>>)), spaced_b64),
      ])
    })
  Nil
}

pub fn images_reader_and_bytes_gate_unbound_extension_handles_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let raw = <<"hello-image":utf8>>
  let b64 = bit_array.base64_encode(raw, True)
  let hash = digest.hex(digest.sha256(<<b64:utf8>>))
  let raw_b = <<"session-b-image":utf8>>
  let b64_b = bit_array.base64_encode(raw_b, True)
  let hash_b = digest.hex(digest.sha256(<<b64_b:utf8>>))
  let assert Ok(Nil) =
    storage.query(host, fn(db) {
      images.insert(host, db, [#(hash, b64), #(hash_b, b64_b)])
    })
  let assert Ok(img) = types.image("image/png", b64, 1, 1, 11)
  let assert Ok(stored_a) =
    types.stored_image(
      "image/png",
      hash,
      string.code_unit_size(b64),
      fn() { Ok(b64) },
      1,
      1,
      bit_array.byte_size(raw),
    )
  let assert Ok(stored_b_raw) =
    types.stored_image(
      "image/png",
      hash_b,
      string.code_unit_size(b64_b),
      fn() { Error(Nil) },
      1,
      1,
      bit_array.byte_size(raw_b),
    )

  let unbound_denied = storage.declare(storage.new(ledger, "ext", []), [])
  let bound = storage.bind(unbound_denied, "session-a")
  let unbound_history =
    storage.declare(storage.new(ledger, "ext", []), [capability.History])
  let bound_history = storage.bind(unbound_history, "session-a")

  // images.reader requires History across sessions and refuses unprivileged bound handles.
  assert images.reader(unbound_denied)(hash) == Error(Nil)
  assert images.reader(bound)(hash) == Error(Nil)
  assert images.reader(unbound_history)(hash) == Ok(b64)
  assert images.reader(bound_history)(hash) == Ok(b64)

  // images.read_in is host-only.
  assert storage.query(host, fn(db) { images.read_in(host, db, hash) })
    == Ok(b64)
  assert storage.query(unbound_denied, fn(db) {
      images.read_in(unbound_denied, db, hash)
    })
    == Error(Nil)
  assert storage.query(bound, fn(db) { images.read_in(bound, db, hash) })
    == Error(Nil)
  assert storage.query(unbound_history, fn(db) {
      images.read_in(unbound_history, db, hash)
    })
    == Error(Nil)

  // images.bytes enforces two-session isolation for StoredData.
  assert images.bytes(unbound_denied, img) == Error(Nil)
  assert images.bytes(unbound_denied, stored_a) == Error(Nil)
  assert images.bytes(bound, img) == Ok(raw)
  assert images.bytes(bound, stored_a) == Ok(raw)
  assert images.bytes(bound, stored_b_raw) == Error(Nil)
  assert images.bytes(unbound_history, img) == Ok(raw)
  assert images.bytes(unbound_history, stored_b_raw) == Ok(raw_b)

  // history.read_input requires History across sessions.
  let packed = transcript_codec.pack(types.User("hello"))
  assert history.read_input(unbound_denied, packed) == Error(Nil)
  assert history.read_input(bound, packed) == Error(Nil)
  assert history.read_input(unbound_history, packed) == Ok(types.User("hello"))
  assert history.read_input(host, packed) == Ok(types.User("hello"))
  assert store.close(ledger) == Ok(Nil)
}

pub fn links_create_in_requires_host_or_declared_table_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let without_table = storage.declare(storage.new(ledger, "ext", []), [])
  let with_table =
    storage.declare(storage.new(ledger, "links", ["workspace_links"]), [])
  let assert Error(_) =
    storage.query(without_table, fn(db) { links.create_in(without_table, db) })
  let assert Ok(Nil) =
    storage.query(with_table, fn(db) { links.create_in(with_table, db) })
  let assert Ok(Nil) = storage.query(host, fn(db) { links.create_in(host, db) })
  assert store.close(ledger) == Ok(Nil)
}

pub fn host_only_extension_extractors_refuse_declared_handles_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let declared = storage.declare(storage.new(ledger, "ext", []), [])
  let bound = storage.bind(declared, "s1")
  let reached = process.new_subject()
  let ping = fn() { process.send(reached, True) }

  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      dummy_selection(),
      peers.empty(),
      declared,
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Error(_) = extension.install([], [], [], startup)

  let transfer_adapter = observed_transfer(ping)
  let #(strategy, notes_layer) = observed_compaction(ping)
  let #(service, provider) = observed_providers(ping)

  let ext =
    extension.Extension(
      "ext",
      "ext",
      [],
      [
        extension.TransferPlugin(transfer_adapter),
        extension.CompactionPlugin(strategy),
        extension.NotesPlugin(notes_layer),
        extension.ServicePlugin(service),
        extension.ModelProviderPlugin(provider),
        extension.CyberCatalogPlugin(fn(_) {
          ping()
          Ok([])
        }),
        extension.CyberAccessPlugin(fn(_) {
          ping()
          Ok(True)
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let installed = [ext]

  assert_transfer_refusals(installed, host, declared)

  assert_compaction_refusals(installed, declared)

  assert_service_refusal(installed, declared)

  let model_ctx =
    extension.ModelContext(
      home: "/tmp",
      session: "s",
      profile: "p",
      provider: "ext",
      model: "m",
      protocol: types.Responses,
      effort: None,
      tier: None,
      fast: False,
      cyber_access: None,
      keys: key_environment.empty(),
      storage: declared,
    )
  let assert extension.FastUnknown(_) =
    extension.fast_mode(installed, model_ctx)
  let assert Error(_) = extension.cyber_catalog(installed, model_ctx)
  let assert Error(_) = extension.cyber_access(installed, model_ctx)
  let assert Error(_) = extension.upstream(installed, model_ctx, None)

  // Ensure none of the gated extension callbacks ran.
  assert process.receive(reached, 0) == Error(Nil)

  // rename_session_choices requires host and valid distinct non-empty names.
  let host_startup = extension.Startup(..startup, storage: host)
  let assert Ok(#(_, [])) = extension.install([], [], [], host_startup)
  let assert Error(_) =
    extension.rename_session_choices(declared, "old", "other")
  let assert Error(_) = extension.rename_session_choices(declared, "old", "ext")
  let assert Error(_) = extension.rename_session_choices(bound, "old", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "ext", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "", "ext")
  let assert Error(_) = extension.rename_session_choices(host, "old", "")
  let assert Ok(0) = extension.rename_session_choices(host, "old", "ext")
  assert store.close(ledger) == Ok(Nil)
}

fn observed_transfer(ping: fn() -> Nil) -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare("ext", [], []),
    bindings: fn(_) {
      ping()
      Ok([])
    },
    disarm: fn(_, _) {
      ping()
      Ok(Nil)
    },
    occurrences: fn(_, _, _) {
      ping()
      Ok([])
    },
    refuse: fn(_, _) {
      ping()
      Ok(None)
    },
    activate: fn(_, _) {
      ping()
      Ok([])
    },
  )
}

fn observed_compaction(
  ping: fn() -> Nil,
) -> #(compaction.Strategy, compaction.Notes) {
  let strategy =
    compaction.Strategy(
      "ext",
      fn(_, _) {
        ping()
        Ok(compaction.View([], None, False, 0))
      },
      fn(_, _) {
        ping()
        Ok(False)
      },
      True,
      compaction.no_horizon,
    )
  let notes_layer =
    compaction.Notes(
      "ext",
      fn(_, _) {
        ping()
        Ok(fn(prepared) { prepared })
      },
      fn(_, _, prepared) {
        ping()
        Ok(prepared)
      },
    )
  #(strategy, notes_layer)
}

fn observed_providers(
  ping: fn() -> Nil,
) -> #(extension.Service, extension.ModelProvider) {
  let service =
    extension.Service(
      fn(_, _) { extension.Admission(extension.DaemonToken, 0) },
      fn(_, _, _, _) {
        ping()
        response.new(204) |> response.set_body(mist.Bytes(bytes_tree.new()))
      },
    )
  let provider =
    extension.ModelProvider(
      ..extension.blank_provider("ext"),
      resolve: Some(fn(_) {
        ping()
        None
      }),
      fast_mode: Some(fn(_) {
        ping()
        extension.FastUnavailable("unused")
      }),
    )
  #(service, provider)
}

fn assert_transfer_refusals(
  installed: List(extension.Extension),
  host: storage.Storage,
  declared: storage.Storage,
) -> Nil {
  let assert [adapter] = extension.transfers(installed)
  let assert Error(_) =
    adapter.bindings(transfer.BindingsContext([], fn(_) { None }, declared))
  let assert Error(_) =
    adapter.disarm(
      declared,
      transfer.Binding(
        transfer.Webhook,
        "id",
        "s",
        "lbl",
        "det",
        None,
        None,
        None,
      ),
    )
  let assert Error(_) = adapter.occurrences(declared, ["s"], 0)
  let assert Error(_) =
    adapter.refuse(declared, transfer.Arrival(transfer.Webhook, "id", "s"))
  let assert Error(_) =
    storage.query(host, fn(db) {
      adapter.activate(transfer.Activation(["s"], dummy_inbox(), declared), db)
    })
  Nil
}

fn assert_compaction_refusals(
  installed: List(extension.Extension),
  declared: storage.Storage,
) -> Nil {
  let assert Some(comp) = extension.compaction(installed)
  let comp_ctx =
    compaction.Context(
      canonical_prefix: None,
      session: "s",
      model: "m",
      source: "src",
      capacity: None,
      session_window: None,
      force: False,
      summarize: fn(_) { Error(compaction.Unfinished("unused")) },
      prior: fn(a) { Ok(compaction.Prior([], a, None)) },
      images: types.any_images,
      compacting: fn(_) { Nil },
      project: fn(_) { Ok([]) },
      replayable: fn() { False },
      current: None,
      storage: declared,
      sizing: compaction.estimated_sizing(
        size.Route("", "", size.by_bytes),
        "",
        [],
      ),
    )
  let assert Error(_) = comp.project(comp_ctx, [])
  let assert Error(_) = comp.compact(comp_ctx, [])

  let assert [note] = extension.notes(installed)
  let prepared = compaction.Prepared([], None, False, 0)
  let assert Error(_) = note.read(comp_ctx, [])
  let assert Error(_) = note.compact(comp_ctx, [], prepared)
  Nil
}

fn dummy_hosts() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(t, _) {
      hosts.Observation(t, "unknown", None, None, None, None)
    },
    exists: fn(_, _) { Error(hosts.Warming) },
    workspace: fn(_) { Error(location.Invalid("/missing")) },
  )
}

fn dummy_kernel_jobs() -> kernel.Jobs {
  kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
    Error(kernel.Unavailable("unused"))
  })
}

fn dummy_session_context(s: String) -> command.Context {
  command.Context(fn(_) { Ok(coerce(Nil)) }, s, fn() { Error(Nil) })
}

fn dummy_daemon(declared: storage.Storage) -> extension.Daemon {
  extension.Daemon(
    "/tmp",
    dummy_inbox(),
    fn(_, _, _) { Error("unused") },
    empty_catalog,
    fn(_) { empty_catalog },
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { [] },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { None },
    dummy_session_context,
    fn(_) { Ok(session_control.RunningState(False)) },
    fn() { Error(Nil) },
    dummy_kernel_jobs(),
    dummy_hosts(),
    worktree.no_origins(),
    fn(_) { dict.new() },
    declared,
  )
}

fn assert_service_refusal(
  installed: List(extension.Extension),
  declared: storage.Storage,
) -> Nil {
  let assert Ok(svc) = extension.service(installed, "ext")
  let daemon = dummy_daemon(declared)
  let req =
    request.new() |> request.set_method(http.Get) |> request.set_body(<<>>)
  let live = request.new() |> request.set_body(coerce(Nil))
  let resp = svc.handle(daemon, [], req, live)
  assert resp.status == 403
}

fn empty_catalog(_: a, _: b) -> List(c) {
  []
}

/// Regression: install published the global defaults, which takes the
/// settings lock, inside the schema savepoint it held open on the writer.
/// Every other write joined that savepoint until it closed, so a settings
/// change that held the lock while it waited for the writer had its write
/// held uncommitted, and lost if the schema rolled back. The defaults are
/// read for publishing, under the lock, only once the schema has committed:
/// a reader already sees the tables install created.
pub fn install_publishes_defaults_after_the_schema_commits_test() -> Nil {
  let path =
    "/tmp/albedo-sdk-install-"
    <> int.to_string(int.absolute_value(unique_integer()))
    <> ".sqlite"
  let ledger = test_store_at(path, test_tables())
  let committed = process.new_subject()
  let watching =
    selection.Selection(..dummy_selection(), enabled_by_default: fn(_) {
      process.send(
        committed,
        store.reading(ledger, fn(conn) {
          albedo_sqlite.rows(
            "SELECT count(*) FROM sqlite_master WHERE name='session_extensions'",
            on: conn,
            with: [],
            expecting: decode.field(0, decode.int, decode.success),
          )
        }),
      )
      True
    })
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      watching,
      peers.empty(),
      storage.host(ledger),
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#(_, [])) =
    extension.install(
      [extension.python_module("probe", "probe", "probe", "", [])],
      [],
      [],
      startup,
    )
  assert process.receive(committed, 0) == Ok(Ok([1]))
  assert store.close(ledger) == Ok(Nil)
  let _ = delete_file(path)
  let _ = delete_file(path <> "-wal")
  let _ = delete_file(path <> "-shm")
  Nil
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "delete")
fn delete_file(path: String) -> Dynamic

pub fn extension_migrate_gates_session_choice_renames_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      dummy_selection(),
      peers.empty(),
      host,
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#(_, [])) = extension.install([], [], [], startup)
  let assert Ok(Nil) =
    storage.query(host, fn(db) {
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO session_extensions(session, name, enabled) VALUES(?1, ?2, ?3)",
          on: db,
          with: [sqlight.text("s1"), sqlight.text("lcm"), sqlight.int(1)],
        ),
      )
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO session_extensions(session, name, enabled) VALUES(?1, ?2, ?3)",
          on: db,
          with: [sqlight.text("s2"), sqlight.text("lcm"), sqlight.int(0)],
        ),
      )
      use _ <- result.try(
        albedo_sqlite.run(
          "INSERT INTO session_extensions(session, name, enabled) VALUES(?1, ?2, ?3)",
          on: db,
          with: [sqlight.text("s1"), sqlight.text("other"), sqlight.int(1)],
        ),
      )
      albedo_sqlite.run(
        "INSERT INTO session_extensions(session, name, enabled) VALUES(?1, ?2, ?3)",
        on: db,
        with: [sqlight.text("s2"), sqlight.text("other"), sqlight.int(0)],
      )
    })

  let read_choices = fn() {
    storage.query(host, fn(db) {
      albedo_sqlite.rows(
        "SELECT session, name, enabled FROM session_extensions ORDER BY session, name",
        on: db,
        with: [],
        expecting: {
          use session <- decode.field(0, decode.string)
          use name <- decode.field(1, decode.string)
          use enabled <- decode.field(2, decode.int)
          decode.success(#(session, name, enabled))
        },
      )
    })
  }
  let migrate_ext = fn(ext_name, migration_name) {
    extension.Extension(
      ext_name,
      ext_name,
      [],
      [
        extension.MigrationPlugin(
          extension.DataMigration(
            migration_name,
            migration.Additive,
            fn(ctx: extension.DataMigrationContext) {
              ctx.rename_migrated_choices()
            },
          ),
        ),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  }

  // Unapproved extension is refused and leaves all session_extensions rows intact.
  let assert Error(_) =
    extension.migrate(
      [migrate_ext("unapproved", "unapproved-rename")],
      ledger,
      "/tmp",
      worktree.no_origins(),
      "/tmp/backup",
    )
  assert read_choices()
    == Ok([
      #("s1", "lcm", 1),
      #("s1", "other", 1),
      #("s2", "lcm", 0),
      #("s2", "other", 0),
    ])

  // Approved coding-lcm extension renames enabled=1 and enabled=0 "lcm" rows while preserving "other".
  let assert Ok([#("coding-lcm-rename", 2)]) =
    extension.migrate(
      [migrate_ext("coding-lcm", "coding-lcm-rename")],
      ledger,
      "/tmp",
      worktree.no_origins(),
      "/tmp/backup",
    )
  assert read_choices()
    == Ok([
      #("s1", "coding-lcm", 1),
      #("s1", "other", 1),
      #("s2", "coding-lcm", 0),
      #("s2", "other", 0),
    ])

  // Re-running is idempotent.
  let assert Ok([#("coding-lcm-rename", 0)]) =
    extension.migrate(
      [migrate_ext("coding-lcm", "coding-lcm-rename")],
      ledger,
      "/tmp",
      worktree.no_origins(),
      "/tmp/backup",
    )

  // Only approved extensions may use DataMigrationContext.transcript_seq_from.
  let lookup_ext = fn(ext_name, migration_name) {
    extension.Extension(
      ext_name,
      ext_name,
      [],
      [
        extension.MigrationPlugin(
          extension.DataMigration(
            migration_name,
            migration.Additive,
            fn(ctx: extension.DataMigrationContext) {
              use found <- result.map(
                storage.reading(ctx.storage, ctx.transcript_seq_from(_, "s1", 1)),
              )
              case found {
                Some(seq) -> seq
                None -> 0
              }
            },
          ),
        ),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  }
  let assert Error(_) =
    extension.migrate(
      [lookup_ext("unapproved", "unapproved-lookup")],
      ledger,
      "/tmp",
      worktree.no_origins(),
      "/tmp/backup",
    )
  // For an approved extension, the callback reaches core's transcript.seqs.
  let assert Error("unused") =
    extension.migrate(
      [lookup_ext("lcm-memory", "lcm-lookup")],
      ledger,
      "/tmp",
      worktree.no_origins(),
      "/tmp/backup",
    )
  assert store.close(ledger) == Ok(Nil)
}

pub fn peers_support_order_independent_lookup_denial_and_retain_test() -> Nil {
  let assert Ok(#(reg_ab, stop_ab)) = peers.start(["discord", "honcho"])
  let gateway =
    peers.DiscordGateway(
      attachment: fn(_) { Ok(#(None, "")) },
      allowed: fn(_, _, _, _, _) { Ok(True) },
      reply: fn(_, _, _, _, _) { Ok(Nil) },
    )
  let memory =
    peers.DiscordMemory(prepare: fn() { fn(_) { Ok(True) } }, wake: fn(_) {
      Nil
    })

  let scoped_discord = peers.scope(reg_ab, "discord")
  let scoped_honcho = peers.scope(reg_ab, "honcho")
  let scoped_other = peers.scope(reg_ab, "other")
  let scoped_imposter = peers.scope(scoped_discord, "honcho")

  // Before registration while unsettled, authorized consumers and host see Starting;
  // unauthorized callers see Unavailable.
  assert peers.lookup_status(scoped_discord, peers.discord_memory())
    == peers.Starting
  assert peers.lookup(scoped_discord, peers.discord_memory()) == None
  assert peers.lookup_status(scoped_honcho, peers.discord_gateway())
    == peers.Starting
  assert peers.lookup(scoped_honcho, peers.discord_gateway()) == None
  assert peers.lookup_status(reg_ab, peers.discord_memory()) == peers.Starting
  assert peers.lookup_status(reg_ab, peers.discord_gateway()) == peers.Starting
  assert peers.lookup_status(scoped_discord, peers.discord_gateway())
    == peers.Unavailable
  assert peers.lookup(scoped_discord, peers.discord_gateway()) == None
  assert peers.lookup_status(scoped_other, peers.discord_memory())
    == peers.Unavailable
  assert peers.lookup(scoped_other, peers.discord_memory()) == None

  // Unauthorized registration fails without modifying entries.
  let assert Error(_) = peers.register(reg_ab, peers.discord_gateway(), gateway)
  let assert Error(_) =
    peers.register(scoped_discord, peers.discord_memory(), memory)
  let assert Error(_) =
    peers.register(scoped_honcho, peers.discord_gateway(), gateway)
  let assert Error(_) =
    peers.register(scoped_imposter, peers.discord_memory(), memory)
  let assert Error(_) =
    peers.register(scoped_other, peers.discord_gateway(), gateway)
  assert peers.lookup_status(reg_ab, peers.discord_gateway()) == peers.Starting
  assert peers.lookup_status(reg_ab, peers.discord_memory()) == peers.Starting

  // Authorized publishers register in either order; registrations stay
  // staged, and consumers see Starting, until the host settles the active set.
  let assert Ok(Nil) =
    peers.register(scoped_discord, peers.discord_gateway(), gateway)
  let assert Ok(Nil) =
    peers.register(scoped_honcho, peers.discord_memory(), memory)
  assert peers.lookup_status(scoped_honcho, peers.discord_gateway())
    == peers.Starting
  assert peers.lookup_status(scoped_discord, peers.discord_memory())
    == peers.Starting
  peers.retain(reg_ab, ["discord", "honcho"])
  let assert peers.Present(_) =
    peers.lookup_status(scoped_honcho, peers.discord_gateway())
  let assert Some(_) = peers.lookup(scoped_honcho, peers.discord_gateway())
  let assert peers.Present(_) =
    peers.lookup_status(scoped_discord, peers.discord_memory())
  let assert Some(_) = peers.lookup(scoped_discord, peers.discord_memory())
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_gateway())
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_memory())
  assert peers.lookup_status(scoped_other, peers.discord_gateway())
    == peers.Unavailable
  assert peers.lookup(scoped_other, peers.discord_gateway()) == None
  assert peers.lookup_status(scoped_discord, peers.discord_gateway())
    == peers.Unavailable

  // Scoped retain is ignored; host retain prunes quarantined owners and settles status.
  peers.retain(scoped_discord, ["honcho"])
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_gateway())
  peers.retain(reg_ab, ["honcho"])
  assert peers.lookup_status(reg_ab, peers.discord_gateway())
    == peers.Unavailable
  assert peers.lookup(reg_ab, peers.discord_gateway()) == None
  assert peers.lookup_status(scoped_honcho, peers.discord_gateway())
    == peers.Unavailable
  assert peers.lookup(scoped_honcho, peers.discord_gateway()) == None
  let assert peers.Present(_) =
    peers.lookup_status(reg_ab, peers.discord_memory())
  let assert Some(_) = peers.lookup(reg_ab, peers.discord_memory())
  // Quarantined caller can no longer look up or register.
  assert peers.lookup_status(scoped_discord, peers.discord_memory())
    == peers.Unavailable
  assert peers.lookup(scoped_discord, peers.discord_memory()) == None
  let assert Error(_) =
    peers.register(scoped_discord, peers.discord_gateway(), gateway)
  stop_ab()

  // Memory first, then gateway.
  let assert Ok(#(reg_ba, stop_ba)) = peers.start(["discord", "honcho"])
  let assert Ok(Nil) =
    peers.register(
      peers.scope(reg_ba, "honcho"),
      peers.discord_memory(),
      memory,
    )
  let assert Ok(Nil) =
    peers.register(
      peers.scope(reg_ba, "discord"),
      peers.discord_gateway(),
      gateway,
    )
  peers.retain(reg_ba, ["discord", "honcho"])
  let assert Some(_) = peers.lookup(reg_ba, peers.discord_memory())
  let assert Some(_) = peers.lookup(reg_ba, peers.discord_gateway())
  stop_ba()

  // Settlement: Pending until retain, then Active for survivors and the host,
  // Inactive for the quarantined; a stopped registry is Inactive and a
  // registry-free handle is Active.
  let assert Ok(#(reg_s, stop_s)) = peers.start(["discord", "honcho"])
  assert peers.settlement(peers.scope(reg_s, "discord")) == peers.Pending
  assert peers.settlement(reg_s) == peers.Pending
  peers.retain(reg_s, ["honcho"])
  assert peers.settlement(peers.scope(reg_s, "discord")) == peers.Inactive
  assert peers.settlement(peers.scope(reg_s, "honcho")) == peers.Active
  assert peers.settlement(reg_s) == peers.Active
  stop_s()
  assert peers.settlement(peers.scope(reg_s, "honcho")) == peers.Inactive
  assert peers.settlement(peers.empty()) == peers.Active
  assert peers.settlement(peers.denied(fn() { "denied" })) == peers.Inactive

  // A publisher that registers and then fails startup never becomes visible:
  // a consumer starting in between sees Starting, then Unavailable.
  let assert Ok(#(reg_q, stop_q)) = peers.start(["discord", "honcho"])
  let assert Ok(Nil) =
    peers.register(peers.scope(reg_q, "honcho"), peers.discord_memory(), memory)
  assert peers.lookup_status(
      peers.scope(reg_q, "discord"),
      peers.discord_memory(),
    )
    == peers.Starting
  peers.retain(reg_q, ["discord"])
  assert peers.lookup_status(
      peers.scope(reg_q, "discord"),
      peers.discord_memory(),
    )
    == peers.Unavailable
  stop_q()

  // A stopped registry refuses instead of panicking its callers.
  let assert Ok(#(reg_stopped, stop_stopped)) = peers.start(["discord"])
  stop_stopped()
  stop_stopped()
  assert peers.lookup_status(reg_stopped, peers.discord_memory())
    == peers.Unavailable
  let assert Error(_) =
    peers.register(
      peers.scope(reg_stopped, "discord"),
      peers.discord_gateway(),
      gateway,
    )
  peers.retain(reg_stopped, ["discord"])

  // Uninstalled publisher reports NotInstalled before and after retain.
  let assert Ok(#(reg_no_honcho, stop_no_honcho)) = peers.start(["discord"])
  let discord_only = peers.scope(reg_no_honcho, "discord")
  assert peers.lookup_status(discord_only, peers.discord_memory())
    == peers.NotInstalled
  assert peers.lookup(discord_only, peers.discord_memory()) == None
  assert peers.lookup_status(reg_no_honcho, peers.discord_memory())
    == peers.NotInstalled
  let assert Error(_) =
    peers.register(
      peers.scope(reg_no_honcho, "honcho"),
      peers.discord_memory(),
      memory,
    )
  peers.retain(reg_no_honcho, ["discord"])
  assert peers.lookup_status(discord_only, peers.discord_memory())
    == peers.NotInstalled
  stop_no_honcho()

  // Empty and denied peers report Unavailable/None.
  assert peers.lookup_status(peers.empty(), peers.discord_gateway())
    == peers.Unavailable
  assert peers.lookup(peers.empty(), peers.discord_gateway()) == None
  let refused = peers.denied(fn() { "denied" })
  let assert Error("denied") =
    peers.register(refused, peers.discord_gateway(), gateway)
  assert peers.lookup_status(refused, peers.discord_gateway())
    == peers.Unavailable
  let assert None = peers.lookup(refused, peers.discord_gateway())
  Nil
}

pub fn extension_session_searches_reject_mismatch_and_bind_session_test() -> Nil {
  let ledger = test_store()
  let host = storage.host(ledger)
  let declared = storage.declare(storage.new(ledger, "ext", []), [])
  let reached = process.new_subject()
  let search_ext =
    extension.Extension(
      "search-ext",
      "search-ext",
      [],
      [
        extension.SearchPlugin(
          web_search.Provider("fake", "Fake", fn(query: web_search.Query) {
            process.send(reached, storage.session(query.storage))
            Ok(web_search.Answer("ok", []))
          }),
        ),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let assert [provider] =
    extension.session_searches([search_ext], ledger, "session-a")
  let assert Error("search query session mismatch") =
    provider.search(web_search.Query("q", 5, "session-b", host))
  assert process.receive(reached, 0) == Error(Nil)

  let assert Ok(answer) =
    provider.search(web_search.Query("q", 5, "session-a", declared))
  assert answer.text == "ok"
  assert process.receive(reached, 0) == Ok(Some("session-a"))
  assert store.close(ledger) == Ok(Nil)
}

pub fn unique_python_modules_deduplicates_canonical_names_test() -> Nil {
  assert extension.unique_python_modules(["mcp", "albedo_plugins.mcp"])
    == ["mcp"]
  assert extension.unique_python_modules(["albedo_plugins.mcp", "mcp"])
    == ["albedo_plugins.mcp"]
  assert extension.unique_python_modules([
      "alpha",
      "albedo_plugins.beta",
      "albedo_plugins.alpha",
      "beta",
    ])
    == ["alpha", "albedo_plugins.beta"]
  Nil
}

pub fn settings_and_credentials_section_helpers_test() -> Nil {
  let home = "/tmp/albedo-sdk-boundary-test-" <> ids.random_hex(8)
  let _ = make_dir(home)

  // Missing documents read as empty; empty section names fail.
  let assert Error(_) = settings.read_extension_section(home, "")
  assert settings.read_extension_section(home, "mcp") == Ok(dict.new())
  assert credentials.mcp_secrets(home) == Ok(dict.new())
  let assert Error(_) = credentials.update_section(home, "", fn(s) { Ok(s) })

  // Unchanged section update does not write creds.json.
  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(s) { Ok(s) })
  assert read_file(home <> "/creds.json") |> result.is_error

  assert_section_writes(home)

  // Sections the host's credential store owns, and unknown ones, refuse.
  let assert Error(_) =
    credentials.update_section(home, "accounts", fn(s) {
      Ok(dict.insert(s, "x", dynamic.string("y")))
    })
  let assert Error(_) =
    credentials.update_section(home, "other", fn(s) {
      Ok(dict.insert(s, "x", dynamic.string("y")))
    })

  assert_nested_updates(home)
  assert_nested_alias_updates()

  assert_section_promotion(home)

  assert_promotion_keeps_nested_write(home)

  // An emptied section is removed, so a service reading it finds none.
  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(_) { Ok(dict.new()) })
  let assert Error(_) = credentials.service(home, "honcho", decode.dynamic)
  let assert Ok(mcp) = credentials.mcp_secrets(home)
  assert dict.has_key(mcp, "kept")

  let _ = del_dir_r(home)
  Nil
}

fn assert_section_writes(home: String) -> Nil {
  // Changed section writes creds.json and preserves other sections.
  let _ =
    write_file(
      home <> "/extensions.json",
      json.object([
        #("mcp", json.object([#("servers", json.object([]))])),
      ])
        |> json.to_string,
    )
  let assert Ok(ext_sec) = settings.read_extension_section(home, "mcp")
  assert dict.has_key(ext_sec, "servers")

  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(s) {
      Ok(dict.insert(s, "token", dynamic.string("abc")))
    })
  let assert Ok(Nil) =
    credentials.update_section(home, "mcp", fn(s) {
      Ok(dict.insert(
        s,
        "srv",
        dynamic.properties([
          #(dynamic.string("bearerToken"), dynamic.string("tok")),
        ]),
      ))
    })
  let assert Ok(mcp) = credentials.mcp_secrets(home)
  assert dict.has_key(mcp, "srv")
  let assert Ok(honcho) =
    credentials.service(home, "honcho", decode.at(["token"], decode.string))
  assert honcho == "abc"
}

fn assert_nested_updates(home: String) -> Nil {
  // A nested update to another section survives the outer commit, and a
  // nested update to the same section is refused before it runs, so only the
  // outer update writes.
  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(s) {
      let assert Ok(Nil) =
        credentials.update_section(home, "mcp", fn(o) {
          Ok(dict.insert(
            o,
            "kept",
            dynamic.properties([
              #(dynamic.string("bearerToken"), dynamic.string("nested")),
            ]),
          ))
        })
      Ok(dict.insert(s, "token", dynamic.string("def")))
    })
  let assert Ok(mcp) = credentials.mcp_secrets(home)
  assert dict.has_key(mcp, "kept")
  let assert Ok("def") =
    credentials.service(home, "honcho", decode.at(["token"], decode.string))
  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(s) {
      let assert Error(_) =
        credentials.update_section(home, "honcho", fn(inner) {
          Ok(dict.insert(inner, "token", dynamic.string("inner")))
        })
      Ok(dict.insert(s, "token", dynamic.string("outer")))
    })
  let assert Ok("outer") =
    credentials.service(home, "honcho", decode.at(["token"], decode.string))
  Nil
}

fn assert_nested_alias_updates() -> Nil {
  // A home spelled relative to the working directory is the same section,
  // so the nested update is still refused. A spelling the lock does not
  // recognise takes its own lock, and the outer update then fails rather than
  // overwrite what the nested one saved.
  let relative = "build/albedo-sdk-boundary-alias-" <> ids.random_hex(8)
  let _ = make_dir(relative)
  let absolute = settings_store.directory(relative)
  let token = fn(home) {
    credentials.service(home, "honcho", decode.at(["token"], decode.string))
  }
  let assert Ok(Nil) =
    credentials.update_section(absolute, "honcho", fn(s) {
      let assert Error(_) =
        credentials.update_section(relative, "honcho", fn(_) {
          panic as "a refused nested update must not run its change"
        })
      Ok(dict.insert(s, "token", dynamic.string("outer")))
    })
  let assert Ok("outer") = token(absolute)
  let detour = "build/../" <> relative
  let assert Error(_) =
    credentials.update_section(absolute, "honcho", fn(s) {
      let assert Ok(Nil) =
        credentials.update_section(detour, "honcho", fn(inner) {
          Ok(dict.insert(inner, "token", dynamic.string("nested")))
        })
      Ok(dict.insert(s, "token", dynamic.string("stale")))
    })
  let assert Ok("nested") = token(absolute)
  let _ = del_dir_r(relative)
  Nil
}

fn assert_section_promotion(home: String) -> Nil {
  // Promotion moves an extension's legacy section into its saved accounts in
  // one write, appending after accounts already saved; host sections refuse.
  let assert Error(_) =
    credentials.promote_section(home, "accounts", fn(s) { Ok(s) })
  let assert Error(_) =
    credentials.promote_section(home, "other", fn(s) { Ok(s) })
  let promote = fn(token) {
    credentials.promote_section(home, "honcho", fn(legacy) {
      Ok(case dict.has_key(legacy, "token") {
        True -> legacy
        False -> dict.insert(legacy, "token", dynamic.string(token))
      })
    })
  }
  let assert Ok(Nil) = promote("unused")
  let assert Error(_) = credentials.service(home, "honcho", decode.dynamic)
  let assert Ok(Nil) = promote("second")
  let assert Ok(Nil) = promote("third")
  let assert Ok(promoted) =
    credentials.accounts(home, "honcho", decode.at(["token"], decode.string))
  assert list.map(promoted, credentials.value) == ["outer", "second", "third"]
}

fn assert_promotion_keeps_nested_write(home: String) -> Nil {
  // Regression: `account` runs under the reentrant lock and may write other
  // sections. Promotion used to merge into the document it read before the
  // callback, dropping those writes.
  let assert Ok(Nil) =
    credentials.update_section(home, "honcho", fn(s) {
      Ok(dict.insert(s, "token", dynamic.string("fourth")))
    })
  let assert Ok(Nil) =
    credentials.promote_section(home, "honcho", fn(legacy) {
      let assert Ok(Nil) =
        credentials.update_section(home, "mcp", fn(o) {
          Ok(dict.insert(
            o,
            "beside",
            dynamic.properties([
              #(dynamic.string("bearerToken"), dynamic.string("side")),
            ]),
          ))
        })
      Ok(legacy)
    })
  let assert Ok(mcp) = credentials.mcp_secrets(home)
  assert dict.has_key(mcp, "beside")
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

pub fn shared_python_modules_allow_shared_overlap_but_refuse_mixed_test() -> Nil {
  let shared_a =
    extension.Prepared(
      "alpha",
      extension.Managed(..extension.empty(), shared_python_modules: [
        "mcp",
        "helper_mod",
      ]),
    )
  let shared_b =
    extension.Prepared(
      "beta",
      extension.Managed(..extension.empty(), shared_python_modules: ["mcp"]),
    )
  let exclusive_c =
    extension.Prepared(
      "gamma",
      extension.Managed(..extension.empty(), python_modules: ["mcp"]),
    )
  let single_mixed =
    extension.Prepared(
      "solo",
      extension.Managed(
        ..extension.empty(),
        python_modules: ["mcp"],
        shared_python_modules: ["mcp"],
      ),
    )

  assert extension.module_clash([shared_a, shared_b]) == None
  let assert Some(_) = extension.module_clash([shared_a, exclusive_c])
  let assert Some(_) = extension.module_clash([single_mixed])
  Nil
}

pub fn count_uses_the_resolved_route_and_restores_the_callers_route_test() -> Nil {
  let ledger = test_store()
  let context =
    extension.ModelContext(
      "/tmp",
      "session",
      "count-test",
      "count-test",
      "model",
      types.Responses,
      None,
      None,
      False,
      None,
      key_environment.empty(),
      storage.host(ledger),
    )
  let assert Ok(expected) =
    network.resolve_model(context.profile, network.Extension(context.provider))
  let other = case expected {
    route.Direct -> route.Proxy(route.Socks5h, "127.0.0.1", 1080)
    _ -> route.Direct
  }
  let provider =
    extension.ModelProvider(
      ..extension.blank_provider(context.provider),
      resolve: Some(fn(_) {
        Some(
          Ok(extension.Upstream(
            "http://127.0.0.1",
            types.Responses,
            fn(_, _) { Error(types.Cancelled) },
            fn(_) { None },
            fn() { None },
            fn(_) { [] },
            types.any_images,
            extension.NoCeiling,
            None,
            None,
            Some(fn(_) {
              case network_context.current() == expected {
                True -> Ok(7)
                False -> Error(types.ConnectionError("wrong count route"))
              }
            }),
            files: None,
            keeps_threads: False,
          )),
        )
      }),
    )
  let ext =
    extension.Extension(
      context.provider,
      "Count fixture",
      [],
      [
        extension.ModelProviderPlugin(provider),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let assert Ok(upstream) = extension.upstream([ext], context, None)
  let assert Some(count) = upstream.count
  network_context.with_route(other, fn() {
    assert count(types.Request("model", None, [], [], None, types.defaults))
      == Ok(7)
    assert network_context.current() == other
  })
  assert store.close(ledger) == Ok(Nil)
}
