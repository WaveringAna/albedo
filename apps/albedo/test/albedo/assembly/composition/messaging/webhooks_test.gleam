//// A full inbox must reject new webhook deliveries rather than silently lose mail.

import albedo/assembly/composition/sdk_c_support
import albedo/kernel/commands/jobs
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/support/trace_lock
import albedo/support/writer_step
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_ext_webhooks/extension as webhooks_ext
import albedo_ext_webhooks/ledger as webhooks
import albedo_ext_webhooks/transfer as webhooks_transfer
import albedo_sdk/command
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/session_control
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import mist
import sqlight

fn sign(body: BitArray, secret: String) -> String {
  let mac = crypto.hmac(body, crypto.Sha256, bit_array.from_string(secret))
  "sha256=" <> string.lowercase(bit_array.base16_encode(mac))
}

fn headers(signature: String) -> List(#(String, String)) {
  [#("x-albedo-signature", signature)]
}

fn database() -> storage.Storage {
  let assert Ok(db) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY,stage TEXT NOT NULL DEFAULT 'idle',moved TEXT); INSERT INTO sessions(id) VALUES('infra'),('other');",
      core_store.tables(),
    )
  let assert Ok(Nil) =
    store.writing(db, fn(connection) {
      use _ <- result.try(extension_sql.create_session_extensions(connection))
      albedo_sqlite.run(
        "INSERT INTO session_extensions(session,name,enabled) VALUES('infra','webhooks',1),('other','webhooks',1)",
        on: connection,
        with: [],
      )
    })
  let db =
    storage.declare(
      storage.new(db, "webhooks", webhooks.tables),
      webhooks_ext.uses,
    )
  let assert Ok(Nil) = webhooks.initialise(db, inbox.extension_inbox())
  db
}

pub fn full_inbox_refuses_new_delivery_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, key)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "outage", None)
  storage.query(db, fn(connection) {
    sqlight.query(
      "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<1000) INSERT INTO mail(id,recipient,sender_name,kind,body,created_at) SELECT 'seed-'||n,'infra','outage','webhook','x',0 FROM nums",
      connection,
      [],
      decode.dynamic,
    )
  })
  |> should.be_ok
  let body = bit_array.from_string("outage")
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    hook.id,
    headers(sign(body, key)),
    body,
    None,
  )
  |> should.equal(Error(webhooks.Overloaded))
  // The refused delivery left no half behind.
  storage.query(db, fn(connection) {
    sqlight.query(
      "SELECT count(*) FROM webhook_deliveries",
      connection,
      [],
      decode.field(0, decode.int, decode.success),
    )
  })
  |> should.equal(Ok([0]))
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Statements the store runs while `run` runs, counted by tracing calls of
/// `sqlight:query/4` in the store's own process. An in-memory store runs
/// every query, read or write, in that process.
fn counted(db: storage.Storage, run: fn() -> a) -> #(Int, a) {
  use <- trace_lock.exclusive
  let owner = storage.owner(db)
  let query = #(atom.create("sqlight"), atom.create("query"), 4)
  trace_pattern(query, True, [Local])
  trace(owner, True, [Call])
  let result = run()
  trace(owner, False, [Call])
  trace_pattern(query, False, [Local])
  // Every trace message the owner sent is in the mailbox once this arrives.
  let ref = trace_delivered(owner)
  let delivered =
    process.new_selector()
    |> process.select_record(atom.create("trace_delivered"), 2, fn(message) {
      decode.run(message, decode.at([2], decode.dynamic)) == Ok(ref)
    })
  await_delivered(delivered)
  // Trace patterns are VM-wide. Other tests can trace additional functions
  // on this process, so count only its calls to sqlight:query/4.
  let calls =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 3, fn(message) {
      decode.run(message, {
        use event <- decode.field(2, decode.dynamic)
        use module <- decode.subfield([3, 0], decode.dynamic)
        use function <- decode.subfield([3, 1], decode.dynamic)
        decode.success(#(event, module, function))
      })
      == Ok(#(
        atom.to_dynamic(atom.create("call")),
        atom.to_dynamic(query.0),
        atom.to_dynamic(query.1),
      ))
    })
  #(drain_calls(calls, 0), result)
}

fn await_delivered(delivered: process.Selector(Bool)) -> Nil {
  case process.selector_receive_forever(delivered) {
    True -> Nil
    False -> await_delivered(delivered)
  }
}

/// The `sqlight:query/4` calls among the trace messages already received,
/// discarding the rest.
fn drain_calls(calls: process.Selector(Bool), count: Int) -> Int {
  case process.selector_receive(calls, 0) {
    Ok(True) -> drain_calls(calls, count + 1)
    Ok(False) -> drain_calls(calls, count)
    Error(Nil) -> count
  }
}

type PatternFlag {
  Local
}

/// With no `{tracer, _}` flag, the calling process receives the messages.
type TraceFlag {
  Call
}

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern(
  function: #(atom.Atom, atom.Atom, Int),
  enable: Bool,
  flags: List(PatternFlag),
) -> Int

@external(erlang, "erlang", "trace")
fn trace(pid: process.Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "trace_delivered")
fn trace_delivered(pid: process.Pid) -> dynamic.Dynamic

fn exec(db: storage.Storage, sql: String) -> Nil {
  let assert Ok(_) =
    storage.query(db, fn(connection) {
      sqlight.query(sql, connection, [], decode.dynamic)
    })
  Nil
}

fn ints(db: storage.Storage, sql: String) -> List(Int) {
  let assert Ok(found) =
    storage.query(db, fn(connection) {
      sqlight.query(
        sql,
        connection,
        [],
        decode.field(0, decode.int, decode.success),
      )
    })
  found
}

/// `count` deliveries of `hook` to `infra`, named `<prefix>-00001` on.
fn deliveries(
  db: storage.Storage,
  hook: String,
  prefix: String,
  count: Int,
) -> Nil {
  exec(
    db,
    "WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n<"
      <> int.to_string(count)
      <> ") INSERT INTO webhook_deliveries(id,hook,name,session,body,body_sha256) SELECT '"
      <> prefix
      <> "-'||printf('%05d',n),'"
      <> hook
      <> "','outage','infra',x'7b7d','' FROM nums",
  )
}

/// What became of a delivery's letter.
type Fate {
  Waiting
  Delivered
  Dropped
}

/// A letter for each of `prefix`'s deliveries, filed under its hook as
/// `accept` files one when `filed`, and unfiled as an older daemon posted
/// it otherwise.
fn letters(
  db: storage.Storage,
  prefix: String,
  fate: Fate,
  filed: Bool,
) -> Nil {
  let #(delivered, dropped) = case fate {
    Waiting -> #("NULL", "NULL")
    Delivered -> #("1000", "NULL")
    Dropped -> #("NULL", "1000")
  }
  let under = case filed {
    True -> "'webhook:'||hook"
    False -> "NULL"
  }
  exec(
    db,
    "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,delivered_at,dropped_at,key) SELECT id,'infra','outage','webhook','{}',0,"
      <> delivered
      <> ","
      <> dropped
      <> ","
      <> under
      <> " FROM webhook_deliveries WHERE id LIKE '"
      <> prefix
      <> "-%'",
  )
}

fn ids(receipts: List(webhooks.Receipt)) -> List(String) {
  list.map(receipts, fn(receipt) { receipt.id })
}

fn page(
  db: storage.Storage,
  hook: String,
  state: String,
) -> #(Int, List(String)) {
  let #(statements, found) =
    counted(db, fn() { webhooks.receipts(db, hook, state, "", 50) })
  let assert Ok(found) = found
  #(statements, ids(found))
}

/// A page of a hook's pending or delivered receipts reads about the rows it
/// returns, not the hook's or its session's history: ten thousand delivered
/// receipts, and ten thousand whose letters were dropped, cost every page a
/// few statements. A dropped letter was never delivered, so its delivery
/// stays pending.
pub fn a_receipt_page_reads_a_page_not_the_history_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(busy, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "busy", None)
  let assert Ok(webhooks.Provisioned(quiet, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "quiet", None)
  deliveries(db, busy.id, "a", 10_000)
  letters(db, "a", Delivered, True)
  deliveries(db, busy.id, "d", 10_000)
  letters(db, "d", Dropped, True)
  // From before the inbox: delivered, with no letter.
  deliveries(db, busy.id, "z", 3)
  exec(
    db,
    "UPDATE webhook_deliveries SET delivered_at='2026-01-01T00:00:00.000Z' WHERE id LIKE 'z-%'",
  )

  // Another hook of the same session reads none of those letters.
  let #(statements, found) = page(db, quiet.id, "pending")
  found |> should.equal([])
  { statements <= 3 } |> should.be_true
  let #(statements, found) = page(db, quiet.id, "delivered")
  found |> should.equal([])
  { statements <= 3 } |> should.be_true

  deliveries(db, quiet.id, "q", 3)
  letters(db, "q", Waiting, True)
  let #(statements, found) = page(db, quiet.id, "pending")
  found |> should.equal(["q-00001", "q-00002", "q-00003"])
  { statements <= 3 } |> should.be_true

  // The dropped deliveries are the busy hook's pending ones.
  let #(statements, found) = page(db, busy.id, "pending")
  list.length(found) |> should.equal(50)
  list.all(found, string.starts_with(_, "d-")) |> should.be_true
  { statements <= 3 } |> should.be_true

  // Delivered pages pass over the dropped ones without reading them, and
  // merge in the deliveries from before the inbox in id order.
  let #(statements, found) = page(db, busy.id, "delivered")
  list.length(found) |> should.equal(50)
  list.all(found, string.starts_with(_, "a-")) |> should.be_true
  { statements <= 3 } |> should.be_true
  let assert Ok(last) =
    counted(db, fn() {
      webhooks.receipts(db, busy.id, "delivered", "a-09999", 50)
    }).1
  ids(last) |> should.equal(["a-10000", "z-00001", "z-00002", "z-00003"])
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Overview reads share one queue lookup across every hook.
pub fn management_overviews_batch_queue_reads_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(busy, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "busy", None)
  let assert Ok(webhooks.Provisioned(quiet, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "quiet", None)
  let assert Ok(webhooks.Provisioned(other, _)) =
    webhooks.create_at(
      db,
      home,
      webhooks.Human,
      "other",
      "another-session",
      None,
    )
  deliveries(db, busy.id, "b", 2)
  letters(db, "b", Waiting, True)
  exec(
    db,
    "UPDATE mail SET last_error=CASE id WHEN 'b-00001' THEN 'older' ELSE 'newest' END WHERE id LIKE 'b-%'",
  )
  let busy_overview = webhooks.Overview(busy, 2, Some("newest"))

  let #(statements, overview) =
    counted(db, fn() { webhooks.management_overview(db, "infra") })
  assert statements == 4
  overview
  |> should.equal(
    Ok(#(
      [
        busy_overview,
        webhooks.Overview(quiet, 0, None),
        webhooks.Overview(other, 0, None),
      ],
      False,
    )),
  )

  let #(statements, overview) =
    counted(db, fn() {
      storage.snapshot(db, fn(connection) {
        use hook <- result.try(webhooks.find_in(connection, busy.id))
        webhooks.overview_in(db, connection, hook)
      })
    })
  assert statements == 3
  overview |> should.equal(Ok(busy_overview))
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// The deliveries an older daemon left: delivered before its inbox
/// existed, waiting since before it, and posted unfiled, ten thousand of
/// the first.
fn older(db: storage.Storage, hook: String) -> Nil {
  deliveries(db, hook, "old", 10_000)
  exec(
    db,
    "UPDATE webhook_deliveries SET delivered_at='2026-01-01T00:00:00.000Z' WHERE id LIKE 'old-%'",
  )
  deliveries(db, hook, "waiting", 2)
  deliveries(db, hook, "new", 10)
  letters(db, "new", Delivered, False)
}

/// Every pending and delivered receipt of `hook` shows, from its first page.
fn shown(db: storage.Storage, hook: String) -> Nil {
  let assert Ok(pending) =
    webhooks.receipts(db, hook, "pending", "", 50) |> result.map(ids)
  pending |> should.equal(["waiting-00001", "waiting-00002"])
  let assert Ok(delivered) =
    webhooks.receipts(db, hook, "delivered", "", 50) |> result.map(ids)
  // The ten filed letters sort before the deliveries from before the inbox.
  list.take(delivered, 10)
  |> list.all(string.starts_with(_, "new-"))
  |> should.be_true
  list.length(delivered) |> should.equal(50)
}

/// A daemon upgrading from one that posted letters unfiled gives each
/// delivery the filed letter `accept` gives a new one, once: a page at a
/// time, and on no later startup.
pub fn an_upgrade_files_each_delivery_once_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "outage", None)
  older(db, hook.id)
  // The home has not upgraded yet.
  exec(db, "DELETE FROM webhook_upgrades")

  let #(first, migrated) =
    counted(db, fn() { webhooks.initialise(db, inbox.extension_inbox()) })
  migrated |> should.equal(Ok(Nil))
  // A page of 500 at a time, not a statement per delivery.
  { first < 200 } |> should.be_true
  ints(db, "SELECT count(*) FROM mail WHERE id LIKE 'old-%'")
  |> should.equal([0])
  shown(db, hook.id)

  // The next startup reads none of the history again.
  let #(again, migrated) =
    counted(db, fn() { webhooks.initialise(db, inbox.extension_inbox()) })
  migrated |> should.equal(Ok(Nil))
  { again < 10 } |> should.be_true
  // Each delivery that waited without a letter has exactly one now.
  ints(db, "SELECT count(*) FROM mail WHERE id LIKE 'waiting-%'")
  |> should.equal([2])
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Sessions an import brings from an older daemon are settled as the import
/// goes live, through the transfer adapter, so their receipts show at once.
///
/// Regression: the hooks such an import brings hold the reference to no key
/// that the import wrote in place of their secret, and no marker, because an
/// older build exported neither. The move's report named nothing to set up
/// again, since an older source lists no bindings. `activate` now marks the
/// reference and names each imported hook.
pub fn an_import_settles_its_sessions_deliveries_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "outage", None)
  older(db, hook.id)
  exec(
    db,
    "UPDATE webhook_hooks SET secret='albedo-creds:imported', secret_ref=NULL",
  )
  webhooks.receipts(db, hook.id, "pending", "", 50)
  |> should.equal(Ok([]))
  let adapter = webhooks_transfer.adapter()
  let #(statements, settled) =
    counted(db, fn() {
      storage.query(db, fn(connection) {
        adapter.activate(
          transfer.Activation(["infra"], inbox.extension_inbox(), db),
          connection,
        )
      })
    })
  let assert Ok([_]) = settled
  { statements < 200 } |> should.be_true
  shown(db, hook.id)
  ints(db, "SELECT count(*) FROM webhook_hooks WHERE secret_ref IS secret")
  |> should.equal([1])
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// The intake reaches a hook through the mounted service, which exists only
/// while `webhooks` is enabled globally. A session that disabled `webhooks`
/// refuses deliveries through that route.
pub fn the_mounted_intake_refuses_disabled_and_moved_sessions_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "outage", None)
  let assert Ok(service) =
    extension.service([webhooks_ext.extension()], "webhooks")
  let path = ["hooks", hook.id, "deliveries"]
  service.admission(path, http.Post).authorization
  |> should.equal(extension.SignedBody)
  let body = bit_array.from_string("{\"status\":\"down\"}")
  let daemon = routing_daemon(home, storage.ledger(db))
  let deliver = fn(daemon, id, secret) {
    let req =
      request.new()
      |> request.set_method(http.Post)
      |> request.set_header("x-albedo-signature", sign(body, secret))
      |> request.set_body(body)
    service.handle(
      daemon,
      ["hooks", id, "deliveries"],
      req,
      request.new() |> request.set_body(coerce(Nil)),
    )
  }
  let assert Ok(webhooks.Provisioned(second_hook, second_secret)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "updates", None)
  deliver(daemon, hook.id, secret).status |> should.equal(202)
  exec(
    db,
    "UPDATE session_extensions SET enabled=0 WHERE session='infra' AND name='webhooks'",
  )
  deliver(daemon, hook.id, secret).status |> should.equal(404)

  exec(db, "UPDATE sessions SET moved='{}' WHERE id='infra'")
  let notes = process.new_subject()
  let daemon =
    extension.Daemon(..daemon, tell_refused: fn(session, what) {
      process.send(notes, #(session, what))
    })
  let check_gone = fn(daemon, id, secret, detail) {
    let reply = deliver(daemon, id, secret)
    assert reply.status == 410
    let assert mist.Bytes(tree) = reply.body
    let assert Ok(body) = bytes_tree.to_bit_array(tree) |> bit_array.to_string
    assert json.parse(body, decode.at(["code"], decode.string))
      == Ok("session_moved")
    assert json.parse(body, decode.at(["detail"], decode.string)) == Ok(detail)
  }
  check_gone(
    daemon,
    hook.id,
    secret,
    "this hook's session moved to another daemon, which has no url for this hook; ask its owner for one there",
  )
  assert process.receive(notes, 0)
    == Ok(#("infra", "A delivery to webhook outage"))

  let url = "https://new.example/hooks/outage"
  let assert Ok(_) = webhooks.retire(db, second_hook.id, url)
  let known_host =
    extension.Daemon(..daemon, moved_host: fn(session) {
      assert session == "infra"
      Ok(Some("new-host"))
    })
  let detail =
    "this hook's session moved to new-host; send deliveries to " <> url
  check_gone(known_host, second_hook.id, second_secret, detail)
  assert process.receive(notes, 0)
    == Ok(#("infra", "A delivery to webhook updates"))
  check_gone(known_host, second_hook.id, second_secret, detail)
  assert process.receive(notes, 0) == Error(Nil)
  let unavailable =
    extension.Daemon(..daemon, moved_host: fn(_) { Error("store unavailable") })
  let failed = deliver(unavailable, second_hook.id, second_secret)
  assert failed.status == 503
  let assert mist.Bytes(tree) = failed.body
  let assert Ok(body) = bytes_tree.to_bit_array(tree) |> bit_array.to_string
  assert json.parse(body, decode.at(["code"], decode.string))
    == Ok("storage_failed")
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

/// Regression: intake read creds.json before its writer callback read the
/// hook, so a rotation that committed between the two left the hook naming
/// a key the file it had read lacked, and a delivery signed with the new key
/// was refused. Intake now reads both again.
pub fn a_delivery_during_a_rotation_verifies_with_the_new_key_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, _)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "rotating", None)
  // Hold the writer, so the delivery reads creds.json and then waits.
  let held = process.new_subject()
  process.spawn(fn() {
    storage.writing(db, fn(connection) {
      let release = process.new_subject()
      process.send(held, release)
      let assert Ok(reference) = process.receive(release, 5000)
      // The rotation's commit, ahead of the delivery.
      albedo_sqlite.run(
        "UPDATE webhook_hooks SET secret=?, secret_ref=? WHERE id=?",
        on: connection,
        with: [
          sqlight.text(reference),
          sqlight.text(reference),
          sqlight.text(hook.id),
        ],
      )
    })
  })
  let assert Ok(release) = process.receive(held, 5000)
  let new_secret = "rotated-secret-0123456789"
  let body = bit_array.from_string("{\"event\":\"ping\"}")
  let accepted = process.new_subject()
  process.spawn(fn() {
    process.send(
      accepted,
      webhooks.accept_at(
        db,
        inbox.extension_inbox(),
        home,
        hook.id,
        headers(sign(body, new_secret)),
        body,
        None,
      ),
    )
  })
  // Let the delivery read creds.json and queue behind the held writer before
  // the new key is staged.
  writer_step.await_message(storage.ledger(db), 5000)
  let assert Ok(reference) =
    credentials.stage(home, "webhooks", hook.id, new_secret)
  process.send(release, reference)
  let assert Ok(outcome) = process.receive(accepted, 5000)
  outcome |> result.is_ok |> should.be_true
}

fn routing_daemon(home: String, ledger: store.Store) -> extension.Daemon {
  extension.Daemon(
    home,
    inbox.extension_inbox(),
    fn(_, _, _) { Error("no upstream") },
    empty_catalog,
    fn(_) { empty_catalog },
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Error("unused") },
    ignore_invalidation,
    fn(_, _) { Nil },
    fn(_) { Ok(None) },
    routing_state,
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    jobs.capability(home),
    locations.capability(),
    worktree.origins(),
    fn(_) { Error("no worktrees") },
    fn(_) { dict.new() },
    fn() { Error("no agent relay") },
    extension.unscoped(ledger),
  )
}

fn routing_state(session: String) -> command.Context {
  command.Context(fn(_) { panic as "no session state is read" }, session, fn() {
    Error(Nil)
  })
}

fn empty_catalog(_: a, _: b) -> List(c) {
  []
}

fn ignore_invalidation(_: List(String), _: List(String), _: Bool) -> Nil {
  Nil
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

pub fn per_session_selection_gates_intake_while_moved_returns_gone_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let assert Ok(webhooks.Provisioned(hook, secret)) =
    webhooks.create_at(db, home, webhooks.Human, "infra", "outage", None)
  let body = bit_array.from_string("{\"status\":\"down\"}")
  let valid = headers(sign(body, secret))

  exec(
    db,
    "UPDATE session_extensions SET enabled=0 WHERE session='infra' AND name='webhooks'",
  )
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    hook.id,
    valid,
    body,
    None,
  )
  |> should.equal(Error(webhooks.NotFound))
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    hook.id,
    headers(sign(body, "wrong-secret-0000")),
    body,
    None,
  )
  |> should.equal(Error(webhooks.Unauthorized))

  exec(
    db,
    "UPDATE session_extensions SET enabled=1 WHERE session='infra' AND name='webhooks'",
  )
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    hook.id,
    valid,
    body,
    None,
  )
  |> should.be_ok

  exec(
    db,
    "UPDATE sessions SET moved='{\"transfer_id\":\"t1\"}' WHERE id='infra'",
  )
  webhooks.retire(db, hook.id, "http://127.0.0.1:9999/hook")
  |> should.equal(Ok(Nil))
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    hook.id,
    valid,
    body,
    None,
  )
  |> should.equal(
    Error(webhooks.Gone(
      "infra",
      "outage",
      Some("http://127.0.0.1:9999/hook"),
      True,
    )),
  )
  assert store.close(storage.ledger(db)) == Ok(Nil)
}

pub fn legacy_sqlite_fallback_and_empty_secret_rejection_test() -> Nil {
  use home <- sdk_c_support.home
  let db = database()
  let legacy_secret = "legacy-sqlite-secret-0123456789"
  let assert Ok(Nil) =
    storage.writing(db, fn(connection) {
      albedo_sqlite.run(
        "INSERT INTO webhook_hooks(id,session,name,secret) VALUES('legacy-id','infra','legacy',?),('empty-id','infra','empty','')",
        on: connection,
        with: [sqlight.text(legacy_secret)],
      )
    })

  let body = bit_array.from_string("{\"event\":\"ping\"}")
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    "legacy-id",
    headers(sign(body, legacy_secret)),
    body,
    None,
  )
  |> should.be_ok

  let assert Ok(webhooks.Provisioned(_, new_secret)) =
    webhooks.rotate_at(db, home, webhooks.Human, "infra", "legacy-id", 1, None)
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    "legacy-id",
    headers(sign(body, legacy_secret)),
    body,
    None,
  )
  |> should.equal(Error(webhooks.Unauthorized))
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    "legacy-id",
    headers(sign(body, new_secret)),
    body,
    None,
  )
  |> should.be_ok

  let empty_sig = sign(body, "")
  webhooks.verify(body, empty_sig, "", "sha256=") |> should.be_false
  webhooks.accept_at(
    db,
    inbox.extension_inbox(),
    home,
    "empty-id",
    headers(empty_sig),
    body,
    None,
  )
  |> should.equal(Error(webhooks.Unauthorized))
  assert store.close(storage.ledger(db)) == Ok(Nil)
}
