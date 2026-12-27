//// Kernel ownership and timed-out execution state need nonflaky runtime-level probes.

import albedo/assembly/composition/selection
import albedo/kernel as python
import albedo/kernel/driver
import albedo/kernel/link
import albedo/platform/refusal
import albedo/runtime
import albedo/runtime/catalog as session_catalog
import albedo/runtime/copy_support
import albedo/runtime/state as runtime_state
import albedo/session
import albedo/session/actor/coordinator
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_clock
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleeunit/should

/// The memory the session's kernel driver retains once it settles: after
/// 100 ms without messages it hibernates, which compacts its heap to live
/// data. The barrier comes first so the settled state includes the open. A
/// forced GC after the barrier is not enough: the kernel's late frames, the
/// delayed ack and lazy module loads keep the driver working after its
/// reply, and their garbage, promoted past that GC, counted as ownership
/// under load.
fn kernel_memory(session: runtime.Session) -> Int {
  let _ = driver.events(session.kernel)
  settled_memory(session.kernel, now_ms() + 10_000)
}

/// `erlang:hibernate/0` keeps the caller as the current function, and the
/// driver's loop waits nowhere else: its receive runs in the selector FFI.
/// One `process_info` call samples the state, queue, and memory together, so
/// a message that wakes the driver cannot land between the check and the
/// size.
fn settled_memory(kernel: process.Pid, deadline: Int) -> Int {
  let probe = fn() {
    let sample =
      process_info(kernel, [
        atom.create("status"),
        atom.create("current_function"),
        atom.create("message_queue_len"),
        atom.create("memory"),
      ])
    case decode.run(sample, decode.list(decode.at([1], decode.dynamic))) {
      Ok([status, function, queue, memory]) ->
        case
          status == atom.to_dynamic(atom.create("waiting"))
          && function
          == as_dynamic(#(
            atom.create("albedo@kernel@driver@owner"),
            atom.create("loop"),
            1,
          ))
          && queue == as_dynamic(0)
        {
          True -> decode.run(memory, decode.int) |> result.replace_error(Nil)
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  }
  case poll.until_deadline(deadline, 10, probe) {
    Ok(bytes) -> bytes
    Error(Nil) ->
      panic as {
        "kernel driver never settled: "
        <> string.inspect(
          process_info(kernel, [
            atom.create("status"),
            atom.create("current_function"),
            atom.create("message_queue_len"),
            atom.create("memory"),
          ]),
        )
      }
  }
}

/// Every http request and every turn's worker copies the runtime handle and
/// a session's selection into a fresh process, so neither may carry the
/// installed extensions: the handle shares them, a selection points at them.
pub fn runtime_handle_and_selection_carry_no_installed_copy_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "handle", workspace)
  let assert Ok(_) = runtime.open_session(host, "handle", workspace)
  let baseline = copy_support.captured_words(Nil)
  let installed = runtime.installed(host)
  let assert Ok(enabled) = runtime.global(host)
  // Measured while the runtime lives: its stop releases the shared value,
  // which lands a copy on every heap still holding it.
  let handle_words = copy_support.captured_words(host)
  let installed_words = copy_support.captured_words(installed)
  let enabled_words = copy_support.captured_words(enabled)
  runtime.stop(host)
  scratch.cleanup(workspace)
  should.be_true(list.length(installed) > 10)
  should.be_true(list.length(enabled) > 10)
  // The handle: a subject, a store, and a shared reference.
  should.be_true(handle_words < baseline + 256)
  installed_words |> should.equal(baseline)
  // A session's selection: one cons cell per enabled extension.
  should.be_true(enabled_words < baseline + 256)
}

/// A hundred sessions each write to the store, which a loaded CI disk can
/// stretch past eunit's default limit.
pub fn kernel_host_ownership_does_not_grow_with_the_swarm_test_() -> albedo_property.Timed {
  use <- albedo_property.within(180)
  let workspace = scratch.directory("runtime-workspace-")
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  session_fixture.initialise(host)
  session_fixture.create(host, "first", workspace)
  let assert Ok(first) = runtime.open_session(host, "first", workspace)
  let baseline = kernel_memory(first)
  // A hundred dormant compositions, not a hundred OS processes. None belongs
  // in another kernel's RPC closure or in the worker that boots that kernel.
  list.repeat(Nil, 100)
  |> list.index_map(fn(_, n) {
    let id = "dormant-" <> int.to_string(n)
    session_fixture.create(host, id, workspace)
    let assert Ok(_) = runtime.peek_commands(host, id, workspace)
    let assert Ok(observed) = runtime.observe_loaded(host, id, waiting: 5000)
    observed.kernel |> should.equal(None)
    observed.phase |> should.equal(runtime_state.NoKernel)
  })
  session_fixture.create(host, "last", workspace)
  let assert Ok(last) = runtime.open_session(host, "last", workspace)
  let opened = kernel_memory(last)
  let assert Ok(Some(refreshed)) =
    runtime.reload_desired(host, "last", workspace)
  let rebound = kernel_memory(refreshed)
  runtime.stop(host)
  scratch.cleanup(workspace)
  // Allocator size classes may differ; sibling state must not accumulate.
  should.be_true(opened <= baseline * 2 + 4096)
  should.be_true(rebound <= baseline * 2 + 4096)
}

pub fn hard_timeout_requires_explicit_reset_test() -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "a", "/tmp")
  let assert Ok(session) = runtime.open_session(host, "a", "/tmp")
  // SIGINT is ignored before the timed cell starts: in the same cell, a
  // deadline landing ahead of the signal.signal line under load is a
  // graceful interrupt instead.
  let assert Ok(_) =
    runtime.execute(
      host,
      session,
      "import signal\nsignal.signal(signal.SIGINT, signal.SIG_IGN)",
      10_000,
    )
  // The forced stop asks the kernel to shut down while this cell holds its
  // event loop, so plugin cleanup cannot start: the kernel reports
  // `kernel_cleanup_failed` after its 1.5 s cleanup deadline, inside the
  // driver's 2 s grace, and the gate log shows that report.
  //
  // The kernel's deadline timer starts when it accepts the cell, before the
  // cell reports `cells.started` to the daemon and its code takes the loop. A
  // deadline that lands during that round trip finds the loop free and is a
  // graceful interrupt, so the deadline leaves room for it under load.
  // Block the loop without burning CPU. If the test VM exits before it can
  // force a stop, the wait ends and the detached kernel can expire.
  let assert Ok(execution) =
    runtime.execute(
      host,
      session,
      "import threading\nthreading.Event().wait(30)",
      2000,
    )
  execution.result |> should.equal(Error(python.Lost))
  runtime.open_session(host, "a", "/tmp") |> should.equal(Error(python.Lost))
  runtime.reset_session(host, "a")
  let assert Ok(_) = runtime.open_session(host, "a", "/tmp")
  runtime.stop(host)
}

/// Whether observations answer while a catalog worker waits on the
/// suspended ledger, and whether the catalog then completes. A catalog
/// worker waiting on the real ledger must not own the runtime loop.
fn catalog_does_not_block(
  host: runtime.Runtime,
  home: String,
  id: String,
) -> #(Bool, Bool) {
  let owner = store.owner(runtime.ledger(host))
  use <- suspended(owner)
  let catalogued = process.new_subject()
  process.spawn(fn() {
    process.send(catalogued, runtime.observe_catalog(host, home, id))
  })
  await_store_query(owner, now_ms() + 10_000)
  let loaded = process.new_subject()
  process.spawn(fn() { process.send(loaded, runtime.loaded_sessions(host)) })
  let responsive = process.receive(loaded, 10_000) |> result.is_ok
  let _ = resume_process(owner)
  let completed = case process.receive(catalogued, 10_000) {
    Ok(Ok(_)) -> True
    _ -> False
  }
  #(responsive, completed)
}

pub fn catalog_store_wait_does_not_block_runtime_observations_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "catalog", home)
  let #(responsive, completed) = catalog_does_not_block(host, home, "catalog")
  runtime.stop(host)
  scratch.cleanup(home)
  responsive |> should.be_true
  completed |> should.be_true
}

/// The catalog began against a prepared composition that is removed while
/// its discovery is held. Its eventual response must observe that newer
/// ownership.
fn catalog_forget_while_blocked(
  host: runtime.Runtime,
  home: String,
  id: String,
) -> Result(runtime.CatalogObservation, session_catalog.Failure) {
  let owner = store.owner(runtime.ledger(host))
  use <- suspended(owner)
  let catalogued = process.new_subject()
  process.spawn(fn() {
    process.send(catalogued, runtime.observe_catalog(host, home, id))
  })
  await_store_query(owner, now_ms() + 10_000)
  runtime.forget_session(host, id)
  let _ = resume_process(owner)
  let assert Ok(result) = process.receive(catalogued, 10_000)
    as "the catalog did not complete"
  result
}

/// Runs `body` with `owner` suspended, and resumes it after unless `body`
/// already did.
fn suspended(owner: process.Pid, body: fn() -> a) -> a {
  let _ = suspend_process(owner)
  albedo_protect.finally(run: body, after: fn() {
    albedo_protect.rescue(fn() { resume_process(owner) })
  })
}

/// Waits for the suspended store owner to have a query queued.
fn await_store_query(owner: process.Pid, deadline: Int) -> Nil {
  let found =
    poll.eventually_by(deadline, 10, fn() {
      case
        decode.run(
          process_info(owner, [atom.create("message_queue_len")]),
          decode.at([0, 1], decode.int),
        )
      {
        Ok(length) if length > 0 -> True
        _ -> False
      }
    })
  case found {
    True -> Nil
    False -> panic as "the catalog did not query the store"
  }
}

pub fn stale_catalog_retries_against_current_composition_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  session_fixture.initialise(host)
  session_fixture.create(host, "catalog", home)
  let assert Ok(_) = runtime.peek_commands(host, "catalog", home)
  let assert Ok(initial) = runtime.observe_catalog(host, home, "catalog")
  should.be_true(initial.loaded_revision != None)
  let assert Ok(current) = catalog_forget_while_blocked(host, home, "catalog")
  current.loaded_revision |> should.equal(None)
  runtime.loaded_sessions(host) |> should.equal([])
  let assert Ok(fresh) = runtime.observe_catalog(host, home, "catalog")
  fresh.loaded_revision |> should.equal(None)
  runtime.stop(host)
  scratch.cleanup(home)
}

/// What the preparation callers and held context loaders report.
type Preparation {
  Submitted(caller: process.Pid)
  Held(release: process.Subject(Nil))
  Completed(caller: process.Pid, prepared: Bool)
}

/// The context loader the real composition worker calls. Only an explicit
/// release lets it finish; no process state or runtime messages are
/// injected.
fn hold_preparation(
  events: process.Subject(Preparation),
) -> Result(String, String) {
  let release = process.new_subject()
  process.send(events, Held(release))
  case process.receive(release, 20_000) {
    Ok(Nil) -> Ok("")
    Error(Nil) -> Error("preparation release was not received")
  }
}

/// Captures `reader` while every request's preparation is held in its
/// context loader, then releases them. Answers the capture and whether
/// every preparation then succeeded.
fn capture_during_preparation(
  host: runtime.Runtime,
  reader: session.Session,
  requests: List(#(String, String)),
  events: process.Subject(Preparation),
) -> #(Result(session.Capture, refusal.Refusal), Bool) {
  // Fixture startup follows peek_commands' deadline, not a latency
  // assertion.
  let deadline = now_ms() + 15_000
  let callers =
    list.map(requests, fn(request) {
      let #(id, workspace) = request
      process.spawn_unlinked(fn() {
        let caller = process.self()
        let prepared =
          albedo_protect.rescue(fn() {
            let reply = process.new_subject()
            runtime.prepare_session_async(host, id, workspace, process.send(
              reply,
              _,
            ))
            process.send(events, Submitted(caller))
            process.receive(reply, 15_000)
          })
        process.send(
          events,
          Completed(caller, case prepared {
            Ok(Ok(Ok(_))) -> True
            _ -> False
          }),
        )
      })
    })
  let captured =
    albedo_protect.rescue(fn() {
      let held = await_submitted(events, callers, [], deadline)
      // All actual request sends precede this public owner roundtrip.
      let _ = runtime.loaded_sessions(host)
      let held = await_held(events, held, deadline)
      // The holds are released with the rest after the synchronous capture.
      let captured = session.capture(reader)
      #(captured, release_preparations(events, callers, held, True))
    })
  case captured {
    Ok(result) -> result
    Error(crash) -> {
      // Failure during setup must also release callbacks and drain callers.
      let _ = release_preparations(events, callers, [], True)
      albedo_protect.raise(crash)
    }
  }
}

/// Waits for every caller to submit its request, and answers the holds
/// that began meanwhile.
fn await_submitted(
  events: process.Subject(Preparation),
  callers: List(process.Pid),
  held: List(process.Subject(Nil)),
  deadline: Int,
) -> List(process.Subject(Nil)) {
  case callers {
    [] -> held
    _ ->
      case process.receive(events, int.max(0, deadline - now_ms())) {
        Ok(Submitted(caller)) ->
          await_submitted(
            events,
            list.filter(callers, fn(other) { other != caller }),
            held,
            deadline,
          )
        Ok(Held(release)) ->
          await_submitted(events, callers, [release, ..held], deadline)
        Ok(Completed(..)) -> panic as "a preparation completed before admission"
        Error(Nil) -> panic as "a preparation request was not sent"
      }
  }
}

/// The holds so far, or the next one when there are none.
fn await_held(
  events: process.Subject(Preparation),
  held: List(process.Subject(Nil)),
  deadline: Int,
) -> List(process.Subject(Nil)) {
  use <- bool.guard(held != [], held)
  case process.receive(events, int.max(0, deadline - now_ms())) {
    Ok(Held(release)) -> [release]
    Ok(Submitted(_)) -> await_held(events, held, deadline)
    Ok(Completed(..)) ->
      panic as "a preparation completed before its context held"
    Error(Nil) ->
      panic as "a preparation context did not start before the call deadline"
  }
}

/// Releases every hold, the given ones first, until every caller reports.
fn release_preparations(
  events: process.Subject(Preparation),
  callers: List(process.Pid),
  held: List(process.Subject(Nil)),
  completed: Bool,
) -> Bool {
  list.each(held, process.send(_, Nil))
  case callers {
    [] -> completed
    _ ->
      case process.receive(events, 20_000) {
        Ok(Held(release)) ->
          release_preparations(events, callers, [release], completed)
        Ok(Completed(caller, prepared)) ->
          release_preparations(
            events,
            list.filter(callers, fn(other) { other != caller }),
            [],
            completed && prepared,
          )
        Ok(Submitted(_)) -> release_preparations(events, callers, [], completed)
        Error(Nil) -> False
      }
  }
}

pub fn blocked_preparations_leave_session_capture_responsive_test() -> Nil {
  let home = scratch.directory("runtime-workspace-")
  let events = process.new_subject()
  let held =
    extension.Extension(
      name: "held-context",
      description: "context loading controlled by the test's release barrier",
      requires: [],
      plugins: [
        extension.ContextPlugin(fn(_) { hold_preparation(events) }),
      ],
      initialise: extension.storage_initialise(fn(scope) {
        store.query(storage.ledger(scope), link.apply)
      }),
      tables: [],
      uses: [],
    )
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [held])
  session_fixture.initialise(host)
  let requests =
    // One request per boot slot fills every preparation slot and queues one
    // more, without stacking compose rounds onto the last caller's deadline.
    list.repeat(Nil, runtime_state.boot_slots)
    |> list.index_map(fn(_, index) {
      let id = "preparing-" <> int.to_string(index)
      let workspace = scratch.directory("runtime-workspace-")
      session_fixture.create(host, id, workspace)
      // Keep the blocking loader selected regardless of shared global defaults.
      let assert Ok(_) =
        selection.record_selected(
          runtime.ledger(host),
          id,
          selection.SetSession(held.name, True),
          [],
          [held],
          [held],
          [],
        )
      #(id, workspace)
    })
  session_fixture.create(host, "reader", home)
  let assert Ok(info) =
    history.get(storage.host(runtime.ledger(host)), "reader")
  let assert Ok(reader) = coordinator.start(host, info, home)
  let #(outcome, completed) =
    capture_during_preparation(host, reader, requests, events)
  session.close(reader)
  runtime.stop(host)
  list.each(requests, fn(request) { scratch.cleanup(request.1) })
  scratch.cleanup(home)
  let assert Ok(captured) = outcome
  captured.info.id |> should.equal("reader")
  completed |> should.be_true
}

/// SQLite publication failure can only be placed precisely with an injected
/// trigger. An ordinary daemon request cannot target the post-shutdown gap.
pub fn failed_publication_never_restores_a_dead_kernel_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [
      extension.python_module("module", "fixture", "run", "", []),
    ])
  session_fixture.initialise(host)
  session_fixture.create(host, "publication", workspace)
  let assert Ok(old) = runtime.open_session(host, "publication", workspace)
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "CREATE TRIGGER refuse_publication BEFORE INSERT ON kernel_links BEGIN SELECT RAISE(FAIL, 'publication refused'); END;",
        on: db,
      )
    })
  let assert runtime_state.ApplyFailed(retained, reason) =
    runtime.apply_change(
      host,
      "publication",
      workspace,
      selection.SetSession("module", False),
    )
  retained |> should.equal(None)
  runtime.alive(old) |> should.be_false
  string.contains(reason, "publication refused") |> should.be_true
  let assert Ok(loaded) =
    runtime.observe_loaded(host, "publication", waiting: 5000)
  loaded.loaded_revision |> should.equal(None)
  loaded.kernel |> should.equal(None)
  let assert Ok(chosen) =
    selection.overrides(storage.host(ledger), "publication")
  list.contains(chosen, #("module", False)) |> should.be_true
  let assert Ok(stages) = link.stages(ledger)
  stages |> should.equal([])
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec("DROP TRIGGER refuse_publication", on: db)
    })
  let assert Ok(fresh) = runtime.open_session(host, "publication", workspace)
  runtime.alive(fresh) |> should.be_true
  runtime.stop(host)
  scratch.cleanup(workspace)
}

fn now_ms() -> Int {
  albedo_clock.monotonic_ms()
}

@external(erlang, "erlang", "process_info")
fn process_info(pid: process.Pid, items: List(atom.Atom)) -> Dynamic

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: process.Pid) -> Bool

@external(erlang, "gleam@function", "identity")
fn as_dynamic(value: a) -> Dynamic
