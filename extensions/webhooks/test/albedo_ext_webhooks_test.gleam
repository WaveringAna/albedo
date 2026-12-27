//// Unit tests for `albedo_ext_webhooks` secret storage in `creds.json`,
//// legacy SQLite fallback, empty-secret rejection, selection gating, and
//// transfer secret redaction/rewrites.

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_ext_webhooks/extension as webhooks_ext
import albedo_ext_webhooks/generated/request
import albedo_ext_webhooks/ledger as webhooks
import albedo_ext_webhooks/transfer as webhooks_transfer
import albedo_sdk/core_tables
import albedo_sdk/credentials
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/session_info
import albedo_sdk/settings_documents
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer as sdk_transfer
import albedo_sqlite
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/set
import gleam/string
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn webhook_optional_secret_and_required_fields_test() -> Nil {
  let name = #(dynamic.string("name"), dynamic.string("build"))
  let secret = dynamic.string("secret")
  let create = fn(fields) {
    request.decode("webhooks.create", dynamic.properties([name, ..fields]))
  }
  assert create([]) == Ok(request.Create("build", None))
  assert create([#(secret, dynamic.nil())]) == Ok(request.Create("build", None))
  assert create([#(secret, dynamic.string("s"))])
    == Ok(request.Create("build", Some("s")))
  let invalid = Error("invalid webhook arguments")
  assert create([#(secret, dynamic.int(3))]) == invalid
  assert create([#(dynamic.string("extra"), dynamic.int(3))]) == invalid
  let id = #(dynamic.string("id"), dynamic.string("hook"))
  let revision = #(dynamic.string("revision"), dynamic.int(3))
  let header = #(dynamic.string("header"), dynamic.string("x-signature"))
  // The Python caller supplies its default. A raw frame must carry the prefix.
  let missing = dynamic.properties([id, revision, header])
  assert request.decode("webhooks.configure", missing) == invalid
  assert request.decode("webhooks.enable", dynamic.properties([id])) == invalid
  assert request.decode("webhooks.enable", dynamic.properties([id, revision]))
    == Ok(request.Enable("hook", 3))
  assert request.decode("webhooks.other", missing)
    == Error("unknown webhook method")
}

fn sign(body: BitArray, secret: String) -> String {
  let mac = digest.hmac_sha256(body, <<secret:utf8>>)
  "sha256=" <> digest.hex(mac)
}

fn headers(signature: String) -> List(#(String, String)) {
  [#("x-albedo-signature", signature)]
}

fn temp_home(run: fn(String) -> Nil) -> Nil {
  let path = "/tmp/albedo-webhooks-test-" <> ids.random_hex(8)
  let assert True = make_dir(path) == ok_atom()
  run(path)
  let _ = del_dir_r(path)
  Nil
}

fn stub_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: fn(conn, session) {
        albedo_sqlite.rows(
          "SELECT stage, moved FROM sessions WHERE id = ?",
          on: conn,
          with: [sqlight.text(session)],
          expecting: {
            use stage <- decode.field(0, decode.string)
            use moved <- decode.field(1, decode.optional(decode.string))
            decode.success(session_info.Standing(
              importing: stage == "importing",
              moved: option.is_some(moved),
            ))
          },
        )
        |> albedo_sqlite.optional_first
      },
      importing: fn(_, _) { Ok(set.new()) },
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: mail_tables(),
    images: core_tables.Images(payload: unused_two, insert: fn(_, _) { Ok(Nil) }),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) { Ok(None) }),
  )
}

fn unused_one(_: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_: a, _: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_: a, _: b, _: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_: a, _: b, _: c, _: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_: a, _: b, _: c, _: d, _: e) -> Result(value, String) {
  Error("unused")
}

fn empty_rows(_: a, _: b) -> Result(List(row), String) {
  Ok([])
}

fn mail_tables() -> core_tables.Mail {
  core_tables.Mail(
    statuses: empty_rows,
    queued: empty_rows,
    filed: fn(_, _, _, _, _) { Ok([]) },
    unfiled_recipients: empty_rows,
    file: fn(_, _, _) { Ok(Nil) },
    requested: empty_rows,
    open_counts: unused_two,
  )
}

fn stub_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(True) },
    post_in: fn(conn, item) {
      let key = case item.key {
        input.Filed(id, _) -> id
        input.Once(id) | input.Latest(id) -> id
        input.Unkeyed -> ids.random_hex(8)
      }
      albedo_sqlite.run(
        "INSERT INTO mail(id,recipient,body) VALUES(?,?,?)",
        on: conn,
        with: [
          sqlight.text(key),
          sqlight.text(item.to),
          sqlight.text(item.text),
        ],
      )
      |> result.map(fn(_) { True })
      |> result.map_error(input.Failed)
    },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn open_db(default_enabled: Bool) -> #(store.Store, storage.Storage) {
  let assert Ok(ledger) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(albedo_sqlite.exec(
          "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); CREATE TABLE mail(id TEXT PRIMARY KEY,recipient TEXT NOT NULL,body TEXT NOT NULL); INSERT INTO sessions(id) VALUES('s1'),('s2');",
          on: conn,
        ))
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, case default_enabled {
          True -> ["webhooks"]
          False -> []
        })
      },
      stub_tables(),
    )
  let db =
    storage.declare(
      storage.new(ledger, "webhooks", webhooks.tables),
      webhooks_ext.uses,
    )
  let assert Ok(Nil) = webhooks.initialise(db, stub_inbox())
  #(ledger, db)
}

fn read_creds_webhooks(home: String) -> dict.Dict(String, Dynamic) {
  let assert Ok(creds) = settings_documents.read(home, "creds.json")
  let assert Ok(section) = settings_documents.object(creds, "webhooks")
  section
}

/// The key a hook verifies with: what its SQLite column selects.
fn active_secret(db: storage.Storage, home: String, id: String) -> String {
  let assert Ok(secret) =
    credentials.resolve(
      credentials.staged(home, "webhooks"),
      id,
      sqlite_column(db, id),
    )
  secret
}

/// How many secrets `creds.json` holds for hook `id`.
fn staged_count(home: String, id: String) -> Int {
  case dict.get(read_creds_webhooks(home), id) {
    Error(Nil) -> 0
    Ok(row) -> {
      let assert Ok(entries) =
        decode.run(row, decode.dict(decode.string, decode.dynamic))
      dict.size(entries)
    }
  }
}

fn sqlite_secret(db: storage.Storage, id: String) -> String {
  sqlite_column(db, id).value
}

fn sqlite_column(db: storage.Storage, id: String) -> credentials.SecretColumn {
  let assert Ok([column]) =
    storage.snapshot(db, fn(conn) {
      albedo_sqlite.rows(
        "SELECT secret, secret_ref FROM webhook_hooks WHERE id = ?",
        on: conn,
        with: [sqlight.text(id)],
        expecting: {
          use secret <- decode.field(0, decode.string)
          use marker <- decode.field(1, decode.optional(decode.string))
          decode.success(credentials.SecretColumn(secret, marker))
        },
      )
    })
  column
}

pub fn creds_json_stores_rotates_and_cleans_up_secrets_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let inbox = stub_inbox()
  // Existing unrelated sections in creds.json must survive every webhook mutation.
  assert write_file(
      home <> "/creds.json",
      bit_array.from_string("{\"mcp\":{\"srv\":{\"bearerToken\":\"keep\"}}}"),
    )
    == ok_atom()

  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "ci", None)
  // SQLite holds a reference, never the key itself, and never a blank value an
  // older build would read as the key.
  assert sqlite_secret(db, hook.id) != secret
  assert sqlite_secret(db, hook.id) != ""
  assert active_secret(db, home, hook.id) == secret
  assert staged_count(home, hook.id) == 1

  let body = bit_array.from_string("{\"ok\":true}")
  let assert Ok(_) =
    webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, secret)),
      body,
      None,
    )
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, "wrong-secret-0000")),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)

  // Failed rotate (wrong revision) must not overwrite creds.json.
  assert webhooks.rotate_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      hook.revision + 1,
      None,
    )
    == Error(webhooks.Conflict)
  assert active_secret(db, home, hook.id) == secret
  assert staged_count(home, hook.id) == 1

  let assert Ok(webhooks.Provisioned(rotated, new_secret)) =
    webhooks.rotate_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      hook.revision,
      None,
    )
  assert new_secret != secret
  assert active_secret(db, home, hook.id) == new_secret
  // The rotation's commit drops the superseded key.
  assert staged_count(home, hook.id) == 1
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, secret)),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)
  let assert Ok(_) =
    webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, new_secret)),
      body,
      None,
    )

  // Failed delete (stale revision) leaves creds.json untouched.
  assert webhooks.delete_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      rotated.revision - 1,
    )
    == Error(webhooks.Conflict)
  assert active_secret(db, home, hook.id) == new_secret

  let assert Ok(_) =
    webhooks.delete_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      rotated.revision,
    )
  assert dict.is_empty(read_creds_webhooks(home))
  let assert Ok(creds) = settings_documents.read(home, "creds.json")
  let assert Ok(mcp) = settings_documents.object(creds, "mcp")
  assert dict.has_key(mcp, "srv")
  let assert Ok(raw_doc) =
    decode.run(creds, decode.dict(decode.string, decode.dynamic))
  assert !dict.has_key(raw_doc, "webhooks")

  assert store.close(ledger) == Ok(Nil)
}

pub fn failed_create_leaves_creds_json_and_sqlite_clean_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let assert Ok(webhooks.Provisioned(first, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "dup", None)
  assert webhooks.create_at(db, home, webhooks.Human, "s1", "dup", None)
    == Error(webhooks.Invalid("name already used"))
  assert dict.size(read_creds_webhooks(home)) == 1
  assert staged_count(home, first.id) == 1
  assert active_secret(db, home, first.id) == secret

  // Corrupt creds.json makes create fail and cleans up the inserted SQLite row.
  assert write_file(home <> "/creds.json", bit_array.from_string("{not-json"))
    == ok_atom()
  let assert Error(webhooks.Storage(_)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "orphan-check", None)
  let assert Ok([]) =
    storage.snapshot(db, fn(conn) {
      albedo_sqlite.rows(
        "SELECT id FROM webhook_hooks WHERE name = 'orphan-check'",
        on: conn,
        with: [],
        expecting: decode.field(0, decode.string, decode.success),
      )
    })

  assert store.close(ledger) == Ok(Nil)
}

pub fn legacy_sqlite_secret_fallback_and_rotation_migration_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let inbox = stub_inbox()
  let legacy_id = "legacy-hook-id"
  let legacy_secret = "legacy-sqlite-secret-0123456789"
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.run(
        "INSERT INTO webhook_hooks(id,session,name,secret) VALUES(?,'s1','legacy',?)",
        on: conn,
        with: [sqlight.text(legacy_id), sqlight.text(legacy_secret)],
      )
    })

  let body = bit_array.from_string("{\"legacy\":1}")
  let assert Ok(_) =
    webhooks.accept_at(
      db,
      inbox,
      home,
      legacy_id,
      headers(sign(body, legacy_secret)),
      body,
      None,
    )

  // Rotating moves the key into creds.json and leaves SQLite a reference.
  let assert Ok(webhooks.Provisioned(_, new_secret)) =
    webhooks.rotate_at(db, home, webhooks.Human, "s1", legacy_id, 1, None)
  assert sqlite_secret(db, legacy_id) != new_secret
  assert active_secret(db, home, legacy_id) == new_secret
  assert staged_count(home, legacy_id) == 1
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      legacy_id,
      headers(sign(body, legacy_secret)),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)
  let assert Ok(_) =
    webhooks.accept_at(
      db,
      inbox,
      home,
      legacy_id,
      headers(sign(body, new_secret)),
      body,
      None,
    )

  assert store.close(ledger) == Ok(Nil)
}

pub fn a_rotation_that_never_commits_keeps_the_old_key_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let inbox = stub_inbox()
  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "kept", None)
  let body = bit_array.from_string("{\"kept\":true}")
  let accepts = fn(key) {
    webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, key)),
      body,
      None,
    )
    |> result.is_ok
  }

  // A crash after staging a new key, before its commit, changes nothing.
  let assert Ok(_) =
    credentials.stage(home, "webhooks", hook.id, "staged-not-committed")
  assert accepts(secret)
  assert !accepts("staged-not-committed")

  // A creds.json save that fails stops the rotation before its commit.
  assert change_mode(home, 0o500) == ok_atom()
  let failed =
    webhooks.rotate_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      hook.revision,
      None,
    )
  assert change_mode(home, 0o700) == ok_atom()
  let assert Error(webhooks.Storage(_)) = failed
  assert accepts(secret)

  assert store.close(ledger) == Ok(Nil)
}

pub fn sweeping_drops_only_keys_no_hook_can_select_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "swept", None)
  // A key left by an interrupted rotation of a live hook, and one left by a
  // create that stopped before its insert. No operation is committing them:
  // one would hold the settings lock the sweep takes.
  let assert Ok(_) = credentials.stage(home, "webhooks", hook.id, "lost")
  let assert Ok(_) = credentials.stage(home, "webhooks", "creating", "fresh")
  // A hook whose row a session deletion cascaded away.
  let assert Ok(Nil) =
    credentials.update_section(home, "webhooks", fn(rows) {
      let key = dict.from_list([#("secret", dynamic.string("x"))])
      Ok(dict.insert(
        rows,
        "cascaded",
        to_dynamic(dict.from_list([#("k", to_dynamic(key))])),
      ))
    })

  let assert Ok(Nil) = webhooks.sweep_secrets(db, home)
  assert staged_count(home, hook.id) == 1
  assert active_secret(db, home, hook.id) == secret
  assert staged_count(home, "cascaded") == 0
  assert staged_count(home, "creating") == 0

  assert store.close(ledger) == Ok(Nil)
}

pub fn empty_secret_is_always_rejected_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let inbox = stub_inbox()
  let body = bit_array.from_string("{\"empty\":true}")
  let empty_sig = sign(body, "")

  assert !webhooks.verify(body, empty_sig, "", "sha256=")
  assert !webhooks.verify(body, string.drop_start(empty_sig, 7), "", "")

  // A stripped/transferred hook has secret == "" in SQLite and nothing in creds.json.
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.run(
        "INSERT INTO webhook_hooks(id,session,name,secret) VALUES('stripped','s1','stripped','')",
        on: conn,
        with: [],
      )
    })
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      "stripped",
      headers(empty_sig),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)

  // Even an explicit empty string in creds.json cannot verify.
  assert write_file(
      home <> "/creds.json",
      bit_array.from_string("{\"webhooks\":{\"stripped\":\"\"}}"),
    )
    == ok_atom()
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      "stripped",
      headers(empty_sig),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)

  assert store.close(ledger) == Ok(Nil)
}

pub fn selection_gating_and_standing_precedence_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(False)
  let inbox = stub_inbox()
  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "gated", None)
  let body = bit_array.from_string("{\"event\":\"ping\"}")
  let valid = headers(sign(body, secret))

  // Global default is False and session has no override -> NotFound on valid signature.
  assert webhooks.accept_at(db, inbox, home, hook.id, valid, body, None)
    == Error(webhooks.NotFound)
  assert webhooks.accept_at(
      db,
      inbox,
      home,
      hook.id,
      headers(sign(body, "wrong-secret-0000")),
      body,
      None,
    )
    == Error(webhooks.Unauthorized)

  // Per-session opt-in enables delivery even when global default is False.
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.run(
        "INSERT INTO session_extensions(session,name,enabled) VALUES('s1','webhooks',1)",
        on: conn,
        with: [],
      )
    })
  let assert Ok(_) =
    webhooks.accept_at(db, inbox, home, hook.id, valid, body, None)

  // Handle without capability.Selection fails closed.
  let denied_db =
    storage.declare(storage.new(ledger, "webhooks", webhooks.tables), [])
  assert webhooks.accept_at(denied_db, inbox, home, hook.id, valid, body, None)
    == Error(webhooks.NotFound)

  // Importing session returns NotFound even when enabled.
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.run(
        "UPDATE sessions SET stage='importing' WHERE id='s1'",
        on: conn,
        with: [],
      )
    })
  assert webhooks.accept_at(db, inbox, home, hook.id, valid, body, None)
    == Error(webhooks.NotFound)

  // Moved session still returns Gone (HTTP 410) after signature verification.
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.run(
        "UPDATE sessions SET stage='idle', moved='{\"transfer_id\":\"t1\"}' WHERE id='s1'",
        on: conn,
        with: [],
      )
    })
  let assert Ok(Nil) =
    webhooks.retire(db, hook.id, "http://127.0.0.1:9999/hook")
  assert webhooks.accept_at(db, inbox, home, hook.id, valid, body, None)
    == Error(webhooks.Gone(
      "s1",
      "gated",
      Some("http://127.0.0.1:9999/hook"),
      True,
    ))
  assert webhooks.accept_at(db, inbox, home, hook.id, valid, body, None)
    == Error(webhooks.Gone(
      "s1",
      "gated",
      Some("http://127.0.0.1:9999/hook"),
      False,
    ))

  assert store.close(ledger) == Ok(Nil)
}

pub fn transfer_adapter_redacts_and_rewrites_webhook_secrets_test() -> Nil {
  let adapter = webhooks_transfer.adapter()
  assert list.contains(adapter.redacted, #("webhook_hooks", "secret"))
  let assert Ok(rewrite) =
    list.find(adapter.rewrites, fn(r) {
      r.table == "webhook_hooks" && r.column == "secret"
    })
  // The target gets a reference that names no key: deliveries are refused
  // until the secret is rotated there, here or on an older build.
  let assert Ok(rewritten) =
    rewrite.rewrite(<<"super-secret":utf8>>, fn(_) { 0 })
  let assert Ok(column) = bit_array.to_string(rewritten)
  assert column != "" && column != "super-secret"
  // Import activation marks it as a reference, which then selects no key.
  assert credentials.resolve(
      Ok(credentials.no_staged()),
      "h1",
      credentials.SecretColumn(column, Some(column)),
    )
    == Ok("")
  // An older build reads the redacted column as the key and acts on the
  // hook only while it is on, so the hook leaves turned off.
  assert adapter.disabled == [#("webhook_hooks", "enabled")]
}

/// Regression: activation marked whatever `secret` held as a reference, so
/// an import an older build started, and this build resumed after an
/// upgrade, went live with the source's real key. Activation now writes one
/// fresh reference to no key into both columns. A key edit while the session
/// is importing is refused, because activation would replace it.
pub fn activation_leaves_an_imported_hook_with_no_key_test() -> Nil {
  use home <- temp_home
  let #(ledger, db) = open_db(True)
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create_at(db, home, webhooks.Human, "s1", "moved", None)
  // A hook of the same name in another moved session, as a child's.
  let assert Ok(_) =
    webhooks.create_at(db, home, webhooks.Human, "s2", "moved", None)
  // The rows as an older build's import leaves them: the source's key,
  // unmarked.
  let assert Ok(Nil) =
    storage.writing(db, fn(conn) {
      albedo_sqlite.exec(
        "UPDATE webhook_hooks SET secret='source-real-key-0000', secret_ref=NULL; UPDATE sessions SET stage='importing';",
        on: conn,
      )
    })
  assert webhooks.rotate_at(
      db,
      home,
      webhooks.Human,
      "s1",
      hook.id,
      hook.revision,
      None,
    )
    == Error(webhooks.Conflict)
  assert webhooks.create_at(db, home, webhooks.Human, "s1", "another", None)
    == Error(webhooks.Conflict)
  let adapter = webhooks_transfer.adapter()
  let assert Ok(notes) =
    storage.writing(db, fn(conn) {
      adapter.activate(
        sdk_transfer.Activation(["s1", "s2"], stub_inbox(), db),
        conn,
      )
    })
  // The move's report merges equal notes, so each hook needs its own.
  assert list.length(list.unique(notes)) == 2
  let column = sqlite_column(db, hook.id)
  assert column.marker == Some(column.value)
  assert column.value != "source-real-key-0000"
  assert credentials.resolve(
      credentials.staged(home, "webhooks"),
      hook.id,
      column,
    )
    == Ok("")
  assert store.close(ledger) == Ok(Nil)
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, bytes: BitArray) -> Dynamic

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce_atom(value: Dynamic) -> a

fn ok_atom() -> Dynamic {
  coerce_atom(unsafe_binary_to_atom("ok"))
}

@external(erlang, "erlang", "binary_to_atom")
fn unsafe_binary_to_atom(name: String) -> Dynamic
