//// Deterministic process gates exercise preparer/runtime death around readiness
//// and adoption. E2E cannot stop these processes at those mailbox boundaries.

import albedo_protect
import albedo_sdk/extension
import albedo_sdk/worker
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option.{Some}
import gleeunit/should

pub fn ownership_and_adoption_preserve_lifetime_and_event_order_test() -> Nil {
  list.each(
    [
      PreparerNormal,
      PreparerKilled,
      RuntimeBefore,
      RuntimeAfter,
      Adopted,
      WrongCaller,
      Ordered,
    ],
    lifetime,
  )
  list.each([BeforeReady, AfterReady], gated_death)
}

pub fn startup_failure_confirms_death_and_discards_readiness_test() -> Nil {
  list.each([BeforeReady, AfterReady], startup_failure)
}

/// The longest wait for an event a test expects.
const event_ms = 10_000

type Lifetime {
  PreparerNormal
  PreparerKilled
  RuntimeBefore
  RuntimeAfter
  Adopted
  WrongCaller
  Ordered
}

/// Where a gated worker is held: before it reports ready, or just after.
type Gate {
  BeforeReady
  AfterReady
}

/// A stand-in runtime: it runs each adoption it is asked to, as itself.
type Adoption =
  #(fn() -> Result(Nil, String), Subject(Result(Nil, String)))

fn start_runtime() -> #(Pid, Subject(Adoption)) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let asks = process.new_subject()
      process.send(ready, asks)
      serve_runtime(asks)
    })
  let assert Ok(asks) = process.receive(ready, event_ms)
  #(pid, asks)
}

fn serve_runtime(asks: Subject(Adoption)) -> Nil {
  let #(adopt, reply) = process.receive_forever(asks)
  process.send(reply, adopt())
  serve_runtime(asks)
}

/// Has the runtime adopt the worker, which must succeed.
fn adopt(
  runtime: Subject(Adoption),
  adopt: fn() -> Result(Nil, String),
) -> Nil {
  let reply = process.new_subject()
  process.send(runtime, #(adopt, reply))
  assert process.receive(reply, event_ms) == Ok(Ok(Nil))
    as "the runtime's adoption failed"
}

fn lifetime(mode: Lifetime) -> Nil {
  let #(runtime, asks) = start_runtime()
  let prepared = process.new_subject()
  let business = process.new_subject()
  let preparer =
    process.spawn_unlinked(fn() {
      let finish = process.new_subject()
      let owner = extension.preparation_owner(runtime)
      let assert Ok(started) = worker.start(owner, serve(_, business), 5000)
      process.send(prepared, #(started, finish))
      process.receive_forever(finish)
    })
  let preparation = process.monitor(preparer)
  let assert Ok(#(started, finish)) = process.receive(prepared, event_ms)
    as "the preparer did not start a worker"
  let worker.Started(inbox, start_adopt, close) = started
  let assert Ok(worker_pid) = process.subject_owner(inbox)
  let monitor = process.monitor(worker_pid)
  use <- albedo_protect.finally(after: fn() {
    kill_wait(worker_pid)
    kill_wait(preparer)
    kill_wait(runtime)
    process.demonitor_process(monitor)
    process.demonitor_process(preparation)
  })
  case mode {
    PreparerNormal -> {
      process.send(finish, Nil)
      down(preparation)
      down_normal(monitor)
    }
    PreparerKilled -> {
      kill_wait(preparer)
      down_normal(monitor)
    }
    RuntimeBefore -> {
      kill_wait(runtime)
      down_normal(monitor)
      let assert Error(_) = start_adopt()
      Nil
    }
    RuntimeAfter -> {
      adopt(asks, start_adopt)
      kill_wait(runtime)
      down_normal(monitor)
    }
    Adopted -> {
      adopt(asks, start_adopt)
      process.send(finish, Nil)
      down(preparation)
      adopt(asks, start_adopt)
      process.send(inbox, "alive")
      assert process.receive(business, event_ms) == Ok(#(worker_pid, "alive"))
        as "the adopted worker did not run"
    }
    WrongCaller -> {
      let assert Error(_) = start_adopt()
      adopt(asks, start_adopt)
    }
    Ordered -> {
      process.send(inbox, "first")
      process.send(inbox, "second")
      // A refused lifecycle call proves the unadopted loop has run past the
      // queued business messages without consuming them.
      let assert Error(_) = start_adopt()
      assert process.receive(business, 0) == Error(Nil)
        as "the worker ran before adoption"
      adopt(asks, start_adopt)
      assert process.receive(business, event_ms) == Ok(#(worker_pid, "first"))
      assert process.receive(business, event_ms) == Ok(#(worker_pid, "second"))
    }
  }
  close()
  assert !process.is_alive(worker_pid)
  close()
  let assert Error(_) = start_adopt()
  Nil
}

fn serve(
  running: worker.Running(String),
  business: Subject(#(Pid, String)),
) -> Nil {
  case worker.receive(running) {
    Ok(message) -> {
      process.send(business, #(process.self(), message))
      serve(running, business)
    }
    Error(Nil) -> Nil
  }
}

/// What a gated start reports to the test.
type Watch {
  Watch(
    /// The worker the start spawned.
    spawned: Subject(Pid),
    /// Lets a worker held before readiness report ready.
    releases: Subject(Subject(Nil)),
    /// The worker that reported ready.
    ready: Subject(Pid),
    /// Ends the starter's hold, failing its start.
    fails: Subject(Subject(Nil)),
    /// The starter, once its failed start left no readiness behind.
    failed_cleanly: Subject(Pid),
  )
}

fn watch() -> Watch {
  Watch(
    process.new_subject(),
    process.new_subject(),
    process.new_subject(),
    process.new_subject(),
    process.new_subject(),
  )
}

/// Gates that hold the worker at `gate` and the starter before readiness.
fn gates(watch: Watch, gate: Gate) -> worker.Gates {
  worker.Gates(
    spawned: process.send(watch.spawned, _),
    before_ready: fn() {
      let release = process.new_subject()
      process.send(watch.releases, release)
      case gate {
        BeforeReady -> process.receive_forever(release)
        AfterReady -> Nil
      }
    },
    after_ready: fn() { process.send(watch.ready, process.self()) },
    hold_start: Some(fn() {
      let fail = process.new_subject()
      process.send(watch.fails, fail)
      process.receive_forever(fail)
    }),
  )
}

/// Starts a gated worker from a new preparer, returning the preparer, its
/// monitor, the worker and its monitor once the worker is held at `gate`.
fn gated_start(
  watch: Watch,
  gate: Gate,
  runtime: Pid,
  after_start: fn() -> Nil,
) -> #(Pid, process.Monitor, Pid, process.Monitor) {
  let preparer =
    process.spawn_unlinked(fn() {
      let owner = extension.preparation_owner(runtime)
      let assert Error(Nil) =
        worker.start_gated(
          owner,
          fn(_) { panic as "an unadopted worker ran" },
          5000,
          gates(watch, gate),
        )
      after_start()
    })
  let preparation = process.monitor(preparer)
  let assert Ok(worker_pid) = process.receive(watch.spawned, event_ms)
    as "the preparer spawned no worker"
  let monitor = process.monitor(worker_pid)
  case gate {
    BeforeReady -> Nil
    AfterReady -> {
      assert process.receive(watch.ready, event_ms) == Ok(worker_pid)
        as "the worker did not report ready"
    }
  }
  #(preparer, preparation, worker_pid, monitor)
}

/// A preparer that dies while its worker starts takes the worker with it.
fn gated_death(gate: Gate) -> Nil {
  let #(runtime, _) = start_runtime()
  let watch = watch()
  let #(preparer, preparation, worker_pid, monitor) =
    gated_start(watch, gate, runtime, fn() { Nil })
  use <- albedo_protect.finally(after: fn() {
    kill_wait(worker_pid)
    kill_wait(preparer)
    kill_wait(runtime)
    process.demonitor_process(monitor)
    process.demonitor_process(preparation)
  })
  kill_wait(preparer)
  let assert Ok(release) = process.receive(watch.releases, event_ms)
  process.send(release, Nil)
  down_normal(monitor)
}

/// A start that fails after spawning confirms the worker is dead and leaves
/// no readiness in the starter's mailbox.
fn startup_failure(gate: Gate) -> Nil {
  let #(runtime, _) = start_runtime()
  let watch = watch()
  let #(preparer, preparation, worker_pid, monitor) =
    gated_start(watch, gate, runtime, fn() {
      assert mailbox_size() == 0 as "readiness outlived the failed start"
      process.send(watch.failed_cleanly, process.self())
    })
  use <- albedo_protect.finally(after: fn() {
    kill_wait(worker_pid)
    kill_wait(preparer)
    kill_wait(runtime)
    process.demonitor_process(monitor)
    process.demonitor_process(preparation)
  })
  let assert Ok(fail) = process.receive(watch.fails, event_ms)
  process.send(fail, Nil)
  assert process.receive(watch.failed_cleanly, event_ms) == Ok(preparer)
    as "the failed start did not settle"
  assert !process.is_alive(worker_pid)
  down(monitor)
  down(preparation)
}

fn down_normal(monitor: process.Monitor) -> Nil {
  assert await_down(monitor) == Ok(process.Normal)
    as "the worker crashed or survived"
}

fn down(monitor: process.Monitor) -> Nil {
  let assert Ok(_) = await_down(monitor) as "the process survived"
  Nil
}

fn await_down(monitor: process.Monitor) -> Result(process.ExitReason, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(event_ms)
}

fn kill_wait(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  down(monitor)
}

fn mailbox_size() -> Int {
  let assert Ok(size) =
    decode.run(
      process_info(process.self(), atom.create("message_queue_len")),
      decode.at([1], decode.int),
    )
  size
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: atom.Atom) -> Dynamic

type Observed {
  Observed(session: String, event: extension.SessionEvent)
}

type Note {
  WorkerStarted(pid: Pid)
  Delivered(session: String, event: extension.SessionEvent)
}

fn serve_worker(
  running: worker.Running(Observed),
  notes: Subject(Note),
) -> Nil {
  case worker.receive(running) {
    Ok(Observed(session, event)) -> {
      process.send(notes, Delivered(session, event))
      serve_worker(running, notes)
    }
    Error(Nil) -> Nil
  }
}

fn session(id: String) -> extension.Session {
  extension.Session(
    id: id,
    call: fn(_, _) { Error("not used") },
    refresh: fn(_) { Nil },
    awaited: fn() { False },
  )
}

/// Exercise the packaged callbacks together. Native tests above cover owner
/// death and wrong-caller adoption; this catches missing forwarding or wiring.
pub fn observer_forwards_events_and_wires_adopt_and_close_test() -> Nil {
  let notes = process.new_subject()
  let assert Ok(owned) =
    worker.observer(
      extension.preparation_owner(process.self()),
      fn(running) {
        process.send(notes, WorkerStarted(process.self()))
        serve_worker(running, notes)
      },
      fn(handle, event) { Observed(handle.id, event) },
      5000,
    )
  let managed = extension.owned_value(owned)
  managed.observe(session("first"), extension.Stirred)
  let assert Ok(Nil) = managed.adopt()
  let assert Ok(WorkerStarted(worker_pid)) = process.receive(notes, 5000)
  process.receive(notes, 5000)
  |> should.equal(Ok(Delivered("first", extension.Stirred)))
  managed.observe(session("second"), extension.Compacted)
  process.receive(notes, 5000)
  |> should.equal(Ok(Delivered("second", extension.Compacted)))
  managed.close()
  process.is_alive(worker_pid) |> should.be_false
  managed.close()
}
