//// Deterministic fault placement for runtime ownership regressions. Every
//// function either holds a real process at a gate the test controls or reads
//// a fact from a live process; none of them injects runtime messages or
//// rewrites production modules.
////
//// Messages read from another process's mailbox are matched by their Gleam
//// type, so a change to that type recompiles this module with it.

import albedo/assembly/composition/extensions
import albedo/kernel as python
import albedo/kernel/driver
import albedo/kernel/process/spare
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/state as runtime_state
import albedo/support/scratch
import albedo_clock
import albedo_property/poll as test_poll
import albedo_protect
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list
import gleam/option
import gleam/result

// Bindings.

@external(erlang, "erlang", "suspend_process")
fn suspend_process(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: Pid) -> Bool

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, List(Dynamic))

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, on: Bool, flags: List(Dynamic)) -> Int

@external(erlang, "sys", "get_state")
fn get_state(pid: Pid) -> runtime_state.State

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(Nil)) -> spare.Atomics

/// A value read from a mailbox, as the type its sender used.
@external(erlang, "gleam@function", "identity")
fn coerce(value: a) -> b

// Suspension.

/// A suspended process keeps its mailbox, so a worker blocked on it stays
/// blocked until the test resumes it. Suspension is the gate; the test
/// releases it explicitly on every path.
pub fn suspend(pid: Pid) -> Nil {
  let assert True = suspend_process(pid)
  Nil
}

pub fn resume(pid: Pid) -> Nil {
  let _ = albedo_protect.rescue(fn() { resume_process(pid) })
  Nil
}

/// The kernel handle inside a runtime Session is the kernel's driver.
pub fn kernel_pid(session: runtime.Session) -> Pid {
  session.kernel
}

// Mailboxes.

fn messages(pid: Pid) -> List(Dynamic) {
  process_info(pid, atom.create("messages")).1
}

/// The `#(tag, message)` a subject delivered, when `value` is one.
fn delivered(value: Dynamic) -> Result(#(Dynamic, Dynamic), Nil) {
  decode.run(value, {
    use tag <- decode.field(0, decode.dynamic)
    use message <- decode.field(1, decode.dynamic)
    decode.success(#(tag, message))
  })
  |> result.replace_error(Nil)
}

/// Polls `check` every few milliseconds until it holds, for at most
/// `budget_ms`.
fn eventually(
  check: fn() -> Result(a, Nil),
  budget_ms: Int,
  what: String,
) -> a {
  let deadline = albedo_clock.monotonic_ms() + budget_ms
  poll(check, deadline, what)
}

fn poll(check: fn() -> Result(a, Nil), deadline: Int, what: String) -> a {
  case test_poll.until_deadline(deadline, 2, check) {
    Ok(value) -> value
    Error(Nil) -> panic as what
  }
}

/// The apply worker is the process whose rebind call waits in the
/// suspended kernel driver's mailbox. Nothing else sends that call, so the
/// mailbox names the worker without guessing from spawn order.
pub fn rebind_caller(kernel: Pid) -> Pid {
  let tag = atom.to_dynamic(atom.create("albedo_kernel"))
  use <- eventually(_, 15_000, "the rebind call did not arrive")
  messages(kernel)
  |> list.find_map(fn(message) {
    case delivered(message) {
      Ok(#(sent_to, request)) if sent_to == tag ->
        case coerce(request) {
          driver.Rebind(reply:, ..) -> process.subject_owner(reply)
          _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

/// Trace identifies the exact worker's result without consuming the
/// suspended runtime's mailbox. Its presence, not worker readiness,
/// establishes this race.
pub fn release_and_await_finished(
  worker: Pid,
  runtime: Pid,
  release: fn() -> Nil,
) -> Nil {
  // Only the worker's send flag is traced: a call trace pattern is VM-wide,
  // and a parallel copy of this test turning it off would lose this one's
  // barrier.
  let flags = [
    atom.to_dynamic(atom.create("send")),
    coerce(#(atom.create("tracer"), process.self())),
  ]
  let _ = trace(worker, True, flags)
  use <- albedo_protect.finally(after: fn() {
    trace(worker, False, [atom.to_dynamic(atom.create("send"))])
  })
  release()
  let sent =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 4, fn(trace) {
      decode.run(trace, {
        use from <- decode.field(1, decode.dynamic)
        use kind <- decode.field(2, atom.decoder())
        use message <- decode.field(3, decode.dynamic)
        use to <- decode.field(4, decode.dynamic)
        decode.success(#(from, atom.to_string(kind), message, to))
      })
    })
  let finished = await_finished(sent, worker, runtime)
  // The trace may arrive before the message is enqueued. The runtime is
  // suspended, so once the result is in its mailbox it stays there.
  use <- eventually(_, 15_000, "the worker's result never reached the runtime")
  case list.contains(messages(runtime), finished) {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

fn await_finished(
  sent: process.Selector(Result(#(Dynamic, String, Dynamic, Dynamic), _)),
  worker: Pid,
  runtime: Pid,
) -> Dynamic {
  let assert Ok(Ok(#(from, kind, message, to))) =
    process.selector_receive(sent, 15_000)
    as "the worker's result was not sent"
  let finished = case delivered(message) {
    Ok(#(_, inner)) ->
      case coerce(inner) {
        runtime_state.Finished(..) -> True
        _ -> False
      }
    Error(Nil) -> False
  }
  case
    from == coerce(worker)
    && kind == "send"
    && to == coerce(runtime)
    && finished
  {
    True -> message
    False -> await_finished(sent, worker, runtime)
  }
}

pub fn with_runtime_cleanup(
  runtime: Pid,
  workspace: String,
  run: fn() -> a,
) -> a {
  albedo_protect.finally(run, fn() {
    kill_process(runtime)
    scratch.cleanup(workspace)
  })
}

pub fn runtime_state(owner: Pid) -> runtime_state.State {
  get_state(owner)
}

fn runtime_owner(host: runtime.Runtime) -> Pid {
  let assert Ok(owner) = process.subject_owner(host.subject)
  owner
}

pub fn submitted_count(owner: Pid) -> Int {
  messages(owner)
  |> list.count(fn(message) {
    case delivered(message) {
      Ok(#(_, inner)) ->
        case coerce(inner) {
          runtime_state.Submitted(..) -> True
          _ -> False
        }
      Error(Nil) -> False
    }
  })
}

/// The call barrier runs after a cancellation notification from the same
/// pool. It establishes that the runtime processed it, without a sleep.
pub fn admission_barrier(host: runtime.Runtime) -> Nil {
  let _ = runtime.admission_snapshot(host)
  Nil
}

/// Resource death precedes the stop worker's result. Wait for the runtime
/// to settle that result before checking what it still retains.
pub fn await_stopped(host: runtime.Runtime, id: String) -> Nil {
  let owner = runtime_owner(host)
  use <- eventually(_, 15_000, "the stop was not settled")
  case dict.has_key(get_state(owner).stopping, id) {
    False -> Ok(Nil)
    True -> Error(Nil)
  }
}

pub fn await_shutdown(host: runtime.Runtime) -> Nil {
  let owner = runtime_owner(host)
  use <- eventually(_, 15_000, "the shutdown was not admitted")
  case get_state(owner).shutdown {
    option.Some(_) -> Ok(Nil)
    option.None -> Error(Nil)
  }
}

pub fn await_deferred(host: runtime.Runtime, id: String) -> Nil {
  let owner = runtime_owner(host)
  use <- eventually(_, 15_000, "the deferred request was not admitted")
  case dict.has_key(get_state(owner).deferred, id) {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

pub fn await_cancelled(pool: admission.Pool) -> Nil {
  await_stat(pool, "cancelled", fn(count) { count > 0 })
}

pub fn await_cleanup_credits(pool: admission.Pool, count: Int) -> Nil {
  await_stat(pool, "cleanup_credits", fn(credits) { credits == count })
}

pub fn await_reserved(pool: admission.Pool, count: Int) -> Nil {
  await_stat(pool, "reserved", fn(reserved) { reserved == count })
}

pub fn await_cleanup_anchors(pool: admission.Pool, count: Int) -> Nil {
  await_stat(pool, "cleanup_anchors", fn(anchors) { anchors == count })
}

fn await_stat(
  pool: admission.Pool,
  field: String,
  ready: fn(Int) -> Bool,
) -> Nil {
  use <- eventually(_, 15_000, "admission stat " <> field <> " not reached")
  case dict.get(admission.stats(pool), field) {
    Ok(value) ->
      case ready(value) {
        True -> Ok(Nil)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

// Gates.

type Gate {
  Wait(reply: Subject(Nil))
}

/// What a gate hears: a wait, its release, or its test's end.
type GateEvent {
  Waited(reply: Subject(Nil))
  Released
  OwnerGone
}

fn gate_waits(owner: Pid) -> Subject(Gate) {
  process.unsafely_create_subject(
    owner,
    atom.to_dynamic(atom.create("albedo_test_gate")),
  )
}

/// A reusable latch: callbacks wait on it until the test sends `Nil` to the
/// gate, after which every wait returns at once.
pub fn new_gate() -> Subject(Nil) {
  let parent = process.self()
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let release = process.new_subject()
    process.send(ready, release)
    let watch = process.monitor(parent)
    gate_loop(
      process.new_selector()
        |> process.select_map(release, fn(_) { Released })
        |> process.select_map(gate_waits(process.self()), fn(wait) {
          Waited(wait.reply)
        })
        |> process.select_specific_monitor(watch, fn(_) { OwnerGone }),
      False,
      [],
    )
  })
  let assert Ok(release) = process.receive(ready, 5000)
  release
}

fn gate_loop(
  events: process.Selector(GateEvent),
  open: Bool,
  waiting: List(Subject(Nil)),
) -> Nil {
  case process.selector_receive_forever(events) {
    Waited(reply) if open -> {
      process.send(reply, Nil)
      gate_loop(events, open, waiting)
    }
    Waited(reply) -> gate_loop(events, open, [reply, ..waiting])
    Released -> {
      list.each(waiting, process.send(_, Nil))
      gate_loop(events, True, [])
    }
    OwnerGone -> Nil
  }
}

pub fn await_gate(gate: Subject(Nil)) -> Nil {
  let assert Ok(owner) = process.subject_owner(gate)
  let reply = process.new_subject()
  let monitor = process.monitor(owner)
  process.send(gate_waits(owner), Wait(reply))
  let outcome =
    process.new_selector()
    |> process.select_map(reply, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(20_000)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ok(Nil)) -> Nil
    Ok(Error(Nil)) -> panic as "the gate's owner stopped"
    Error(Nil) -> panic as "the gate was not released"
  }
}

fn kill_process(pid: Pid) -> Nil {
  process.kill(pid)
  await_process(pid)
}

pub fn await_down(pid: Pid) -> Nil {
  await_process(pid)
}

fn await_process(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "a process survived"
  Nil
}

// An unknown spare allocation.

type SpareEvent {
  SpareAllocated(worker: Pid, custodian: Pid)
}

/// A spare whose worker the test holds at the gate after its custodian
/// exists, so killing the worker leaves an allocation of unknown outcome.
fn gated_spare(
  events: Subject(SpareEvent),
) -> fn(Pid, List(String)) -> Result(spare.Spare, python.Error) {
  fn(runtime: Pid, _modules: List(String)) {
    let ready = process.new_subject()
    let custodian =
      process.spawn_unlinked(fn() {
        let monitor = process.monitor(runtime)
        process.send(ready, Nil)
        let _ =
          process.new_selector()
          |> process.select_specific_monitor(monitor, fn(_) { Nil })
          |> process.selector_receive_forever
        Nil
      })
    let assert Ok(Nil) = process.receive(ready, 5000)
    process.send(events, SpareAllocated(process.self(), custodian))
    // Held here until the test kills this worker.
    process.sleep_forever()
    Ok(
      spare.Spare(custodian, atomics_new(1, []), dynamic.nil(), fn(_) {
        Ok(Nil)
      }),
    )
  }
}

/// A warmup whose worker dies after allocating its custodian: the runtime
/// keeps the spare's budget as unconfirmed, does not count it warming, and
/// still stops with its custodian.
pub fn unknown_spare_budget() -> Nil {
  let events = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config([], []),
      runtime.Options(
        ..runtime.default_options(),
        spares: 1,
        start_spare: gated_spare(events),
      ),
    )
  let owner = runtime_owner(host)
  use <- albedo_protect.finally(after: fn() {
    let _ = albedo_protect.rescue(fn() { runtime.stop(host) })
    process.kill(owner)
  })
  runtime.want_spares(host)
  let assert Ok(SpareAllocated(worker, custodian)) =
    process.receive(events, 5000)
    as "no spare was allocated"
  let assert [_] = dict.keys(get_state(owner).warming)
  kill_process(worker)
  let settled = {
    use <- eventually(_, 15_000, "the dead worker was not settled")
    let state = get_state(owner)
    case dict.is_empty(state.warming) {
      True -> Ok(state)
      False -> Error(Nil)
    }
  }
  assert settled.unconfirmed_spares == 1
  assert process.is_alive(custodian)
  process.send(host.subject, runtime_state.WantSpares)
  process.send(host.subject, runtime_state.FillSpares)
  let after = get_state(owner)
  assert after.unconfirmed_spares == 1
  assert dict.is_empty(after.warming)
  assert after.spares == []
  runtime.stop(host)
  await_process(custodian)
}

// Admission cleanup.

/// The messages a stand-in runtime receives from its admission pool.
type Fake {
  Submitted(admission.Ticket, Fake)
  Cancelled(admission.Ticket)
  Prepare
  ResetCleanup
}

fn fake_runtime(parent: Subject(admission.Ticket)) -> #(Pid, Subject(Fake)) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let inbox = process.new_subject()
      process.send(ready, inbox)
      fake_loop(inbox, parent)
    })
  let assert Ok(inbox) = process.receive(ready, 5000)
  #(pid, inbox)
}

fn fake_loop(inbox: Subject(Fake), parent: Subject(admission.Ticket)) -> Nil {
  case process.receive_forever(inbox) {
    Submitted(ticket, ResetCleanup) -> process.send(parent, ticket)
    _ -> Nil
  }
  fake_loop(inbox, parent)
}

fn fake_pool(inbox: Subject(Fake)) -> admission.Pool {
  admission.start(inbox, Submitted, Cancelled)
}

/// Direct ingress must remain bounded even when a runtime cannot drain
/// cleanup. This isolates the reservation invariant from scheduler
/// progress.
pub fn cleanup_anchor_bound() -> Nil {
  let cleanups = process.new_subject()
  let #(runtime, inbox) = fake_runtime(cleanups)
  let pool = fake_pool(inbox)
  use <- albedo_protect.finally(after: fn() {
    process.kill(runtime)
    await_process(admission.owner(pool))
  })
  let accepted =
    list.repeat(Nil, 512)
    |> list.filter_map(fn(_) {
      admission.submit(
        pool,
        admission.Preparation,
        "anchor",
        fn(_) { Prepare },
        fn(_) { Nil },
      )
      |> result.map(fn(ticket) {
        admission.required(pool, "anchor", admission.Reset, fn() {
          ResetCleanup
        })
        admission.cancel(ticket)
        admission.release(ticket)
        ticket
      })
      |> result.replace_error(Nil)
    })
  let count = list.length(accepted)
  let stats = admission.stats(pool)
  assert count > 0 && count < 512
  assert result.unwrap(dict.get(stats, "owned_reserved"), 0) <= count
  assert dict.get(stats, "public_reserved") == Ok(count)
  list.each(accepted, fn(_) {
    let assert Ok(cleanup) = process.receive(cleanups, 5000)
      as "a cleanup was not forwarded"
    admission.complete(cleanup, fn() { Nil })
  })
  let assert Ok(next) =
    admission.submit(
      pool,
      admission.Preparation,
      "after-cleanup",
      fn(_) { Prepare },
      fn(_) { Nil },
    )
  admission.cancel(next)
  admission.release(next)
}

/// The failure callback is a deterministic gate between claiming
/// cancellation and its remaining bookkeeping. Owner teardown must not
/// escape as badarg.
pub fn teardown_during_cancel() -> Nil {
  let #(runtime, inbox) = fake_runtime(process.new_subject())
  let pool = fake_pool(inbox)
  let entered = process.new_subject()
  let assert Ok(ticket) =
    admission.submit(
      pool,
      admission.Preparation,
      "teardown",
      fn(_) { Prepare },
      fn(_) {
        let gate = process.new_subject()
        process.send(entered, gate)
        let assert Ok(Nil) = process.receive(gate, 10_000)
        Nil
      },
    )
  let results = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(
        results,
        albedo_protect.rescue(fn() { admission.cancel(ticket) }),
      )
    })
  use <- albedo_protect.finally(after: fn() {
    process.kill(caller)
    process.kill(runtime)
  })
  let assert Ok(gate) = process.receive(entered, 5000)
    as "the cancellation was not entered"
  let owner = admission.owner(pool)
  kill_process(owner)
  process.send(gate, Nil)
  let assert Ok(Ok(Nil)) = process.receive(results, 5000)
    as "the cancellation failed or did not return"
  Nil
}
