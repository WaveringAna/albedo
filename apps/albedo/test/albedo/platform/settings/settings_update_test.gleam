//// Callback and encoder rejection are SDK boundaries no HTTP route exposes.
//// A disposable VM isolates ALBEDO_HOME while exercising the real store/lock.

import albedo/assembly/composition/selection
import albedo/runtime/services/core_store
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_env
import albedo_ext_rolling/extension as rolling_extension
import albedo_ext_snapcompact/extension as snapcompact
import albedo_process/lock
import albedo_protect
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/json
import gleam/list
import gleeunit/should

pub fn rejected_updates_leave_saved_bytes_untouched_test() -> Nil {
  fresh_vm.run("'albedo@platform@settings@settings_update_test':isolated()", [])
}

/// Runs `verify` with `ALBEDO_HOME` at a fresh directory. Only a disposable
/// VM may change it.
pub fn isolated() -> Nil {
  let dir = scratch.directory("settings-update-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(dir) })
  albedo_env.set("ALBEDO_HOME", dir)
  verify()
}

fn section() -> settings.Section(Int) {
  let count = settings.whole("count", "Count", "Fixture count", 0, 0, 10)
  let decoder = {
    use count <- settings.value(count)
    decode.success(count)
  }
  settings.section(
    "update-fixture",
    "Update fixture",
    settings.Tools,
    [settings.field(count)],
    decoder,
    fn(count) {
      case count <= 5 {
        True -> Ok(count)
        False -> Error("fixture cross-field constraint")
      }
    },
  )
}

fn encode(count: Int) -> List(settings.Edit) {
  [settings.Set("count", json.int(count))]
}

pub fn verify() -> Nil {
  let section = section()
  // Missing sections must feed their defaults to the callback.
  write("{\"unrelated\":{\"keep\":true}}")
  settings.update(section, encode, fn(count) { Ok(count + 1) })
  |> should.equal(Ok(1))
  settings.load_section(section) |> should.equal(Ok(1))
  let before = read()

  verify_rejected_updates(section, before)

  verify_removals(section)

  write("{\"raisedCaps\":{\"other\":true},\"unrelated\":{\"keep\":true}}")
  selection.raise_cap("model", True) |> should.equal(Ok(Nil))
  selection.raised_caps() |> list.contains("model") |> should.be_true
  selection.raise_cap("model", False) |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["raisedCaps"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(Ok(dict.from_list([#("other", True)])))
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))

  verify_global_choices()
  verify_publication_order()

  write("{}")
  concurrent(fn(change) { settings.update(section, encode, change) })
  settings.load_section(section) |> should.equal(Ok(2))

  // Malformed existing data must never be repaired by invoking the callback.
  [
    "{",
    "[]",
    "{\"update-fixture\":[]}",
    "{\"update-fixture\":{\"count\":\"wrong type\"}}",
    "{\"update-fixture\":{\"count\":7}}",
  ]
  |> each_invalid(section)
}

fn verify_rejected_updates(
  section: settings.Section(Int),
  before: String,
) -> Nil {
  settings.update(
    section,
    fn(_) { panic as "rejected callback was encoded" },
    fn(_) { Error("refused") },
  )
  |> should.equal(Error("refused"))
  read() |> should.equal(before)

  // A valid typed value can still violate declared field or section rules.
  settings.update(section, encode, fn(_) { Ok(11) }) |> should.be_error
  read() |> should.equal(before)
  settings.update(section, encode, fn(_) { Ok(7) }) |> should.be_error
  read() |> should.equal(before)
  settings.update(
    section,
    fn(_) { [settings.Set("count", json.string("wrong type"))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(before)
}

fn verify_removals(section: settings.Section(Int)) -> Nil {
  write(
    "{\"unrelated\":{\"keep\":true},\"update-fixture\":{\"count\":2,\"keep\":true}}",
  )
  settings.update(section, fn(_) { [settings.Remove("count")] }, Ok)
  |> should.equal(Ok(0))
  json.parse(read(), decode.at(["update-fixture", "keep"], decode.bool))
  |> should.equal(Ok(True))
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))
  let deleted = read()
  settings.update(section, fn(_) { [settings.Remove("count")] }, Ok)
  |> should.equal(Ok(0))
  read() |> should.equal(deleted)
  settings.update(
    section,
    fn(_) { [settings.Remove("keep"), settings.Set("count", json.int(11))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(deleted)
  settings.update(
    section,
    fn(_) { [settings.Remove("count"), settings.Set("count", json.int(1))] },
    Ok,
  )
  |> should.be_error
  read() |> should.equal(deleted)
}

// HTTP settings writes have a different owner and never construct SetGlobal.
fn verify_global_choices() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) =
    store.writing(ledger, extension_sql.create_session_extensions)
  write("{\"enabled\":{\"other\":true},\"unrelated\":{\"keep\":true}}")
  selection.record(
    ledger,
    "unused",
    selection.SetGlobal("skills", True),
    [],
    [],
  )
  |> should.equal(Ok(Nil))
  selection.record(
    ledger,
    "unused",
    selection.SetGlobal("skills", False),
    [],
    [],
  )
  |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["enabled"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(Ok(dict.from_list([#("other", True), #("skills", False)])))

  let installed = [rolling_extension.extension(), snapcompact.extension()]
  selection.record_selected(
    ledger,
    "unused",
    selection.SetGlobal("rolling", True),
    [],
    [],
    installed,
    [],
  )
  |> should.equal(Ok(Nil))
  selection.record_selected(
    ledger,
    "unused",
    selection.SetGlobal("snapcompact", True),
    [],
    [],
    installed,
    [],
  )
  |> should.equal(Ok(Nil))
  json.parse(
    read(),
    decode.at(["enabled"], decode.dict(decode.string, decode.bool)),
  )
  |> should.equal(
    Ok(
      dict.from_list([
        #("other", True),
        #("skills", False),
        #("rolling", False),
        #("snapcompact", True),
      ]),
    ),
  )
  json.parse(read(), decode.at(["unrelated", "keep"], decode.bool))
  |> should.equal(Ok(True))
  // The defaults are published where writer transactions read them, in the
  // same settings-locked change that saved them.
  store.reading(ledger, grants.default_in(_, "snapcompact"))
  |> should.equal(Ok(True))
  store.reading(ledger, grants.default_in(_, "rolling"))
  |> should.equal(Ok(False))
  assert store.close(ledger) == Ok(Nil)
}

/// Regression: a global choice was saved to extensions.json before its
/// defaults were published to SQLite. When the publication failed, the file
/// said off while inherited sessions kept delivering, and a later re-enable
/// kept the old grant. A hand edit stayed unpublished until some session was
/// prepared. The publication now comes first, a failed save publishes the
/// file's defaults again, and `reconcile_defaults` catches up with a hand
/// edit. Each publication retires the grants a disable ends by itself.
fn verify_publication_order() -> Nil {
  let assert Ok(ledger) =
    store_fixture.start_with_schema(
      ":memory:",
      "PRAGMA foreign_keys=ON; CREATE TABLE sessions(id TEXT PRIMARY KEY); INSERT INTO sessions(id) VALUES('s1');",
      core_store.tables(),
    )
  let assert Ok(_) =
    store.writing(ledger, extension_sql.create_session_extensions)
  write("{\"enabled\":{\"skills\":true}}")
  let choose = fn(enabled) {
    selection.record(
      ledger,
      "unused",
      selection.SetGlobal("skills", enabled),
      [],
      [],
    )
  }
  let assert Ok(Nil) = choose(True)
  let first = acquire(ledger)

  // Admissions on the writer keep the previous default while a save is
  // pending, even when the failed save would have retired inherited grants.
  let home = settings.home()
  let entered = process.new_subject()
  let finished = process.new_subject()
  process.spawn(fn() {
    settings_store.with_lock(home, fn() {
      let refused =
        selection.save_then_publish(ledger, home, fn() { [] }, fn() {
          let release = process.new_subject()
          process.send(entered, release)
          process.receive_forever(release)
          Error(Nil)
        })
      process.send(finished, refused)
      Ok(Nil)
    })
  })
  let assert Ok(release) = process.receive(entered, 1000)
  let admitted = store.writing(ledger, grants.default_in(_, "skills"))
  process.send(release, Nil)
  assert process.receive(finished, 1000) == Ok(Error(selection.Unsaved(Nil)))
  assert admitted == Ok(True)
  tokens(ledger) |> should.equal([first])

  // After a successful save, reconciliation can finish a failed publication.
  exec(ledger, "ALTER TABLE extension_defaults RENAME TO hidden_defaults")
  let assert Error(_) = choose(False)
  exec(ledger, "ALTER TABLE hidden_defaults RENAME TO extension_defaults")
  choices() |> should.equal(Ok(dict.from_list([#("skills", False)])))
  tokens(ledger) |> should.equal([first])
  let assert Ok(Nil) = choose(True)

  // A real settings write refusal also preserves the saved selection.
  let _ = change_mode(home, 0o500)
  let refused = choose(False)
  let _ = change_mode(home, 0o700)
  let assert Error(_) = refused
  choices() |> should.equal(Ok(dict.from_list([#("skills", True)])))
  store.reading(ledger, grants.default_in(_, "skills"))
  |> should.equal(Ok(True))

  // The disable's publication itself retires the inherited grant.
  let assert Ok(Nil) = choose(False)
  tokens(ledger) |> should.equal([])
  // A re-enable never revives it.
  let assert Ok(Nil) = choose(True)
  let second = acquire(ledger)
  { second != first } |> should.be_true

  // A hand edit is published by the next reconciliation.
  write("{\"enabled\":{\"skills\":false}}")
  selection.reconcile_defaults(ledger, [], [])
  |> should.equal(Ok([]))
  tokens(ledger) |> should.equal([])
  assert store.close(ledger) == Ok(Nil)
}

/// Acquires s1's inherited grant for skills as a delivery would, reading the
/// published default on the writer.
fn acquire(ledger: store.Store) -> String {
  let assert Ok(_) =
    store.writing(ledger, fn(conn) {
      extension_sql.acquire_effective_grant(
        db: conn,
        name: "skills",
        session: "s1",
        enabled: 1,
      )
    })
  let assert [token] = tokens(ledger)
  token
}

fn tokens(ledger: store.Store) -> List(String) {
  let assert Ok(found) =
    store.reading(ledger, fn(conn) {
      albedo_sqlite.rows(
        "SELECT token FROM session_effective_extension_grants WHERE session='s1' AND name='skills'",
        on: conn,
        with: [],
        expecting: decode.field(0, decode.string, decode.success),
      )
    })
  found
}

fn exec(ledger: store.Store, sql: String) -> Nil {
  let assert Ok(Nil) = store.writing(ledger, albedo_sqlite.exec(sql, on: _))
  Nil
}

fn choices() -> Result(Dict(String, Bool), json.DecodeError) {
  json.parse(
    read(),
    decode.at(["enabled"], decode.dict(decode.string, decode.bool)),
  )
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

fn each_invalid(
  documents: List(String),
  section: settings.Section(Int),
) -> Nil {
  case documents {
    [] -> Nil
    [document, ..rest] -> {
      write(document)
      let called = process.new_subject()
      settings.update(section, encode, fn(_) {
        process.send(called, Nil)
        Ok(1)
      })
      |> should.be_error
      process.receive(called, 0) |> should.be_error
      read() |> should.equal(document)
      each_invalid(rest, section)
    }
  }
}

fn write(document: String) -> Nil {
  let _ = scratch.write(settings.home(), "extensions.json", document)
  Nil
}

fn read() -> String {
  scratch.read(settings.home(), "extensions.json")
}

/// Holds the first update until the lock owner has queued the second
/// writer, then checks that the second saw the first's write. Only this
/// disposable VM traces the lock owner.
fn concurrent(
  update: fn(fn(Int) -> Result(Int, String)) -> Result(Int, String),
) -> Nil {
  let entered = process.new_subject()
  let first_done = process.new_subject()
  let first =
    process.spawn(fn() {
      let result =
        update(fn(count) {
          let release = process.new_subject()
          process.send(entered, release)
          let assert Ok(Nil) = process.receive(release, 10_000)
            as "the first update was not released"
          Ok(count + 1)
        })
      process.send(first_done, result)
    })
  let assert Ok(release) = process.receive(entered, 10_000)
    as "the first update did not enter"
  let ready = process.new_subject()
  let second_done = process.new_subject()
  let second =
    process.spawn(fn() {
      let go = process.new_subject()
      process.send(ready, go)
      let Nil = process.receive_forever(go)
      process.send(second_done, update(fn(count) { Ok(count + 1) }))
    })
  let assert Ok(go) = process.receive(ready, 10_000)
  let assert Ok(lock) = named_pid(atom.create("albedo_process_lock"))
  let loop = #(atom.create("albedo_process@lock"), atom.create("loop"), 1)
  let _ = trace_pattern(loop, True, [Local])
  let _ = trace(lock, True, [Call, Tracer(process.self())])
  use <- albedo_protect.finally(after: fn() {
    let _ = trace(lock, False, [Call])
    let _ = trace_pattern(loop, False, [Local])
    process.unlink(first)
    process.unlink(second)
    process.kill(first)
    process.kill(second)
  })
  process.send(go, Nil)
  await_queued(lock, second)
  process.send(release, Nil)
  assert process.receive(first_done, 10_000) == Ok(Ok(1))
    as "the first update failed"
  assert process.receive(second_done, 10_000) == Ok(Ok(2))
    as "the second update lost the first's write"
}

/// Waits for the lock owner to loop with `writer` waiting on a held key.
fn await_queued(lock: Pid, writer: Pid) -> Nil {
  let owner = pid_dynamic(lock)
  let locks =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 3, fn(message) {
      decode.run(message, {
        use pid <- decode.field(1, decode.dynamic)
        use args <- decode.subfield([3, 2], decode.list(decode.dynamic))
        decode.success(#(pid, args))
      })
    })
    |> process.selector_receive(10_000)
  case locks {
    Error(Nil) -> panic as "the second update never waited on the lock"
    Ok(Ok(#(pid, [locks]))) if pid == owner -> {
      let queued =
        dict.values(as_locks(locks))
        |> list.any(fn(held) {
          list.any(held.waiting, fn(waiter) { waiter.pid == writer })
        })
      case queued {
        True -> Nil
        False -> await_queued(lock, writer)
      }
    }
    Ok(_) -> await_queued(lock, writer)
  }
}

type TraceFlag {
  Call
  Tracer(Pid)
}

type PatternFlag {
  Local
}

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern(
  function: #(atom.Atom, atom.Atom, Int),
  enable: Bool,
  flags: List(PatternFlag),
) -> Int

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, enable: Bool, flags: List(TraceFlag)) -> Int

/// The argument of `lock.loop`, which a trace message carries untyped.
@external(erlang, "gleam@function", "identity")
fn as_locks(locks: Dynamic) -> Dict(Dynamic, lock.Held)

@external(erlang, "gleam@function", "identity")
fn pid_dynamic(pid: Pid) -> Dynamic

fn named_pid(name: atom.Atom) -> Result(Pid, Nil) {
  let found = whereis(name)
  case found == atom.to_dynamic(atom.create("undefined")) {
    True -> Error(Nil)
    False -> Ok(as_pid(found))
  }
}

@external(erlang, "erlang", "whereis")
fn whereis(name: atom.Atom) -> Dynamic

@external(erlang, "gleam@function", "identity")
fn as_pid(found: Dynamic) -> Pid
