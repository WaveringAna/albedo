//// Discord readiness and store-close contention need gates inside the real
//// startup. HTTP cannot hold supervisor initialization or registration
//// acknowledgment, or prove which owned processes have terminated.

import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/ledger
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/supervisor_owner
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleeunit/should

/// The real manager tree under a fresh handle, reporting its supervisor.
fn tree(
  gateway: manager.Manager,
  db: store.Store,
  started: Subject(Pid),
) -> fn() -> Result(Pid, String) {
  fn() {
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      supervision.worker(fn() {
        manager.start(
          gateway,
          storage.new(db, "discord", ledger.tables),
          inbox.extension_inbox(),
          fn(_, _, _) { Nil },
          fn(_) { True },
        )
      })
      |> supervision.timeout(0),
    )
    |> supervisor.start
    |> result.map(fn(started) { started.pid })
    |> result.map_error(string.inspect)
    |> result.map(fn(pid) {
      process.send(started, pid)
      pid
    })
  }
}

pub fn a_failed_startup_leaves_nothing_running_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let gateway = manager.new()
  supervisor_owner.start(store.owner(db), fn() { Error("injected") }, fn(_) {
    Ok(Nil)
  })
  |> should.equal(Error("injected"))
  manager.pid(gateway) |> should.equal(Error(Nil))
  let refused = fn(_) { Error("injected rejection") }
  let crashed = fn(_) { panic as "injected crash" }
  [refused, crashed]
  |> list.each(fn(register) {
    let started = process.new_subject()
    let assert Error(_) =
      supervisor_owner.start(
        store.owner(db),
        tree(gateway, db, started),
        register,
      )
    // The owner stops the tree before it answers.
    let assert Ok(supervisor) = process.receive(started, 0)
    process.is_alive(supervisor) |> should.be_false
    manager.pid(gateway) |> should.equal(Error(Nil))
  })
  assert store.close(db) == Ok(Nil)
}

pub fn startup_answers_once_the_manager_is_owned_test() -> Nil {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let gateway = manager.new()
  let started = process.new_subject()
  let gates = process.new_subject()
  let answer = process.new_subject()
  // Each gate opens a subject in the owner process, which runs both callbacks.
  let gate = fn() {
    let open = process.new_subject()
    process.send(gates, open)
    let assert Ok(Nil) = process.receive(open, 5000)
    Nil
  }
  process.spawn(fn() {
    let outcome =
      supervisor_owner.start(
        store.owner(db),
        fn() {
          gate()
          tree(gateway, db, started)()
        },
        fn(stop) {
          gate()
          store.stop_before_close(db, stop)
        },
      )
    process.send(answer, outcome)
  })
  let assert Ok(initialize) = process.receive(gates, 10_000)
  process.receive(answer, 50) |> should.equal(Error(Nil))
  // Startup must acknowledge the manager even while settings are locked.
  let assert Ok(register) =
    settings_store.lock(
      settings.home(),
      fn() {
        process.send(initialize, Nil)
        process.receive(gates, 5000)
      },
      fn(_) { Error(Nil) },
    )
  let assert Ok(supervisor) = process.receive(started, 0)
  manager.pid(gateway) |> result.is_ok |> should.be_true
  process.receive(answer, 50) |> should.equal(Error(Nil))
  process.send(register, Nil)
  process.receive(answer, 5000) |> should.equal(Ok(Ok(Nil)))
  let assert Ok(running) = manager.pid(gateway)
  // A suspended manager finishes no store work. Closing must still confirm
  // its termination before returning.
  suspend(running)
  assert store.close(db) == Ok(Nil)
  process.is_alive(supervisor) |> should.be_false
  process.is_alive(running) |> should.be_false
  manager.pid(gateway) |> should.equal(Error(Nil))
}

pub fn each_store_gets_its_own_manager_test() -> Nil {
  let assert Ok(first) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(second) = store_fixture.start(":memory:", core_store.tables())
  let one = manager.new()
  let two = manager.new()
  let started = process.new_subject()
  let register = fn(db) { fn(stop) { store.stop_before_close(db, stop) } }
  supervisor_owner.start(
    store.owner(first),
    tree(one, first, started),
    register(first),
  )
  |> should.equal(Ok(Nil))
  supervisor_owner.start(
    store.owner(second),
    tree(two, second, started),
    register(second),
  )
  |> should.equal(Ok(Nil))
  let assert Ok(kept) = manager.pid(two)
  assert store.close(first) == Ok(Nil)
  manager.pid(one) |> should.equal(Error(Nil))
  manager.pid(two) |> should.equal(Ok(kept))
  assert store.close(second) == Ok(Nil)
  manager.pid(two) |> should.equal(Error(Nil))
}

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool

fn suspend(pid: Pid) -> Nil {
  let assert True = suspend_process(pid)
  Nil
}
