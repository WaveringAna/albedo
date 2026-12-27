//// The image call admission's lifecycle when its owner, a caller, a
//// coordinator or a lease ends, and its admission rules. The defects: work
//// that outlives the process that should stop it, a reply lost or misstated
//// when work stops, a released lease that stops work another lease still
//// holds, a slot freed before cancelled work has ended, and calls shared
//// between admissions. Owner and caller failure cannot be injected through
//// the model API, so these drive the admission directly with process
//// monitors and acknowledged barriers, never sleeps or HTTP. Each test
//// starts its own admission, owned by the test process, and leases one
//// session with the test process as both preparer and runtime.
////
//// Some tests look inside the admission's processes: the gate's monitors
//// name its leases and coordinators, and a worker's link names its
//// coordinator. `element` reads the opaque handles' fields for that.

import albedo_ext_imagegen/calls
import albedo_property/poll
import albedo_protect
import albedo_sdk/extension
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/string

type Work =
  Result(String, String)

type Open {
  Open(
    admission: calls.Admission(String),
    stop: fn() -> Nil,
    session: String,
    close: fn() -> Nil,
    lease: Pid,
  )
}

/// A running call: the gate, its coordinator, the caller and its worker, and
/// where the caller's reply and the worker's finish go.
type Running {
  Running(
    gate: Pid,
    coordinator: Pid,
    caller: Pid,
    caller_monitor: process.Monitor,
    worker: Pid,
    finish: Subject(Nil),
    reply: Subject(Work),
  )
}

const unavailable = "image generation admission unavailable or full"

const missing =
  "image generation begin missing, cancelled, or expired; do not replay"

fn uncertain(why: String) -> Work {
  Error(
    "image generation "
    <> why
    <> "; outcome unknown; do not automatically retry",
  )
}

// --- Process introspection ---

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: a) -> b

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> Dynamic

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

/// A value seen as another type, for the pids and bytes the decoders here
/// do not name.
fn coerce(value: a) -> b {
  element(1, #(value))
}

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume(pid: Pid) -> Bool

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, on: Bool, flags: List(Atom)) -> Int

@external(erlang, "erlang", "send")
fn raw_send(pid: Pid, message: Atom) -> Atom

@external(erlang, "erlang", "put")
fn put(key: Atom, value: List(Pid)) -> Dynamic

@external(erlang, "erlang", "get")
fn get(key: Atom) -> List(Pid)

@external(erlang, "erlang", "erase")
fn erase(key: Atom) -> Dynamic

fn tracked() -> Atom {
  atom.create("imagegen_test_pids")
}

/// Kill `pid` when the test ends.
fn track(pid: Pid) -> Pid {
  put(tracked(), [pid, ..get(tracked())])
  pid
}

fn isolated(run: fn(Open) -> Nil) -> Nil {
  put(tracked(), [])
  let open = admit()
  albedo_protect.finally(fn() { run(open) }, fn() {
    open.stop()
    list.each(get(tracked()), stop)
    erase(tracked())
  })
}

fn pids(info: Dynamic, keep: fn(Dynamic) -> Result(Dynamic, Nil)) -> List(Pid) {
  let assert Ok(items) =
    decode.run(info, decode.at([1], decode.list(decode.dynamic)))
  list.filter_map(items, fn(item) {
    case keep(item) {
      Ok(value) ->
        case is_pid(value) {
          True -> Ok(coerce(value))
          False -> Error(Nil)
        }
      Error(Nil) -> Error(Nil)
    }
  })
}

/// The processes `pid` monitors, other than this test.
fn monitors(pid: Pid) -> List(Pid) {
  process_info(pid, atom.create("monitors"))
  |> pids(fn(item) {
    case decode.run(item, decode.at([1], decode.dynamic)) {
      Ok(value) -> Ok(value)
      Error(_) -> Error(Nil)
    }
  })
  |> list.filter(fn(other) { other != process.self() })
}

fn links(pid: Pid) -> List(Pid) {
  process_info(pid, atom.create("links")) |> pids(Ok)
}

fn gate(admission: calls.Admission(String)) -> Pid {
  let assert Ok(pid) = calls.gate_pid(admission)
  pid
}

// --- The admission ---

fn session() -> String {
  int.to_string(int.random(1_000_000_000_000))
}

/// A started admission with one leased session.
fn admit() -> Open {
  let assert Ok(calls.Started(admission, stop)) = calls.start(process.self())
  let _ = track(gate(admission))
  let session = session()
  let #(close, lease) = lease(admission, session)
  Open(admission, stop, session, close, lease)
}

/// A lease of `session` held by this process as preparer and runtime: its
/// close and its process.
fn lease(
  admission: calls.Admission(String),
  session: String,
) -> #(fn() -> Nil, Pid) {
  let before = monitors(gate(admission))
  let owner = extension.preparation_owner(process.self())
  let assert Ok(calls.Lease(adopt, close)) =
    calls.lease(admission, owner, session)
  assert adopt() == Ok(Nil)
  let assert [pid] =
    list.filter(monitors(gate(admission)), fn(pid) {
      !list.contains(before, pid)
    })
  #(close, track(pid))
}

fn held(open: Open) -> #(String, fn() -> Nil) {
  let session = session()
  let #(close, _) = lease(open.admission, session)
  #(session, close)
}

fn with_call(
  admission: calls.Admission(String),
  session: String,
  id: String,
  work: fn() -> Work,
) -> Work {
  case calls.claim(admission, session, id) {
    Ok(call) -> calls.run(call, work)
    Error(refused) -> Error(refused)
  }
}

/// The admission's parked or active coordinators: every process its gate
/// monitors except its owner and the first lease.
fn coordinators(open: Open) -> List(Pid) {
  monitors(gate(open.admission))
  |> list.filter(fn(pid) { pid != open.lease })
  |> list.map(track)
}

/// Begins call "active" and runs work in it that waits to be told to finish.
fn start(open: Open) -> Running {
  assert calls.begin(open.admission, open.session, "active") == Ok(Nil)
  let started = process.new_subject()
  let reply = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      let answer =
        with_call(open.admission, open.session, "active", fn() {
          let finish = process.new_subject()
          process.send(started, #(process.self(), finish))
          let assert Ok(Nil) = process.receive(finish, 60_000)
          Ok("completed")
        })
      process.send(reply, answer)
    })
  let caller_monitor = process.monitor(track(caller))
  let assert Ok(#(worker, finish)) = process.receive(started, 10_000)
  let assert [coordinator] = links(track(worker))
  Running(
    gate(open.admission),
    track(coordinator),
    caller,
    caller_monitor,
    worker,
    finish,
    reply,
  )
}

fn reply(running: Running) -> Work {
  let assert Ok(answer) = process.receive(running.reply, 10_000)
  answer
}

fn down(pid: Pid, monitor: process.Monitor) -> process.ExitReason {
  let assert Ok(reason) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      let assert process.ProcessDown(pid: ended, reason:, ..) = down
      assert ended == pid
      reason
    })
    |> process.selector_receive(2000)
  reason
}

fn ends(pid: Pid) -> fn() -> Nil {
  let monitor = process.monitor(pid)
  fn() {
    let _ = down(pid, monitor)
    Nil
  }
}

fn caller_ends_normally(running: Running) -> Nil {
  assert down(running.caller, running.caller_monitor) == process.Normal
}

fn stop(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ = down(pid, monitor)
  Nil
}

// --- Lifecycle ---

pub fn gate_death_stops_accepted_work_and_replies_normally_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let worker_ended = ends(running.worker)
  stop(running.gate)
  worker_ended()
  assert reply(running) == uncertain("admission owner ended")
  caller_ends_normally(running)
}

pub fn caller_death_stops_accepted_work_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let worker_ended = ends(running.worker)
  let coordinator_ended = ends(running.coordinator)
  process.kill(running.caller)
  let _ = down(running.caller, running.caller_monitor)
  worker_ended()
  coordinator_ended()
}

pub fn coordinator_death_still_stops_accepted_work_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let worker_ended = ends(running.worker)
  stop(running.coordinator)
  worker_ended()
  assert reply(running) == uncertain("cancelled or expired")
  caller_ends_normally(running)
}

pub fn parked_coordinator_dies_with_its_gate_test() -> Nil {
  use open <- isolated
  assert calls.begin(open.admission, open.session, "parked") == Ok(Nil)
  let assert [coordinator] = coordinators(open)
  let coordinator_ended = ends(coordinator)
  stop(gate(open.admission))
  coordinator_ended()
}

pub fn stopping_the_admission_stops_parked_work_test() -> Nil {
  use open <- isolated
  assert calls.begin(open.admission, open.session, "parked") == Ok(Nil)
  let assert [coordinator] = coordinators(open)
  let coordinator_ended = ends(coordinator)
  let gate = gate(open.admission)
  open.stop()
  assert !process.is_alive(gate)
  coordinator_ended()
  assert calls.begin(open.admission, open.session, "after")
    == Error(unavailable)
  // Closing a lease after the admission ended still returns.
  open.close()
}

/// A reload prepares the replacement composition, leasing the session
/// again, before it closes the composition that admitted the call.
fn replace(open: Open) -> Nil {
  let _ = lease(open.admission, open.session)
  open.close()
  assert !process.is_alive(open.lease)
  open.close()
}

pub fn a_replacement_lease_keeps_accepted_work_running_test() -> Nil {
  use open <- isolated
  let running = start(open)
  replace(open)
  assert process.is_alive(running.coordinator)
  assert process.is_alive(running.worker)
  process.send(running.finish, Nil)
  assert reply(running) == Ok("completed")
  caller_ends_normally(running)
}

pub fn cancellation_reaches_work_its_released_lease_admitted_test() -> Nil {
  use open <- isolated
  let running = start(open)
  replace(open)
  let worker_ended = ends(running.worker)
  let coordinator_ended = ends(running.coordinator)
  let assert Ok(Nil) = calls.cancel(open.admission, open.session, "active")
  assert !process.is_alive(running.coordinator)
  worker_ended()
  coordinator_ended()
  assert reply(running) == uncertain("cancelled; upstream may have completed")
  caller_ends_normally(running)
}

pub fn closing_the_last_lease_stops_work_before_returning_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let #(other, _) = held(open)
  assert calls.begin(open.admission, other, "other") == Ok(Nil)
  let worker_ended = ends(running.worker)
  open.close()
  // Close confirms the coordinator ended, and with it the worker.
  assert !process.is_alive(running.coordinator)
  worker_ended()
  assert reply(running) == uncertain("admission owner ended")
  caller_ends_normally(running)
  assert calls.begin(open.admission, open.session, "after")
    == Error(unavailable)
  // Another session's lease still holds its call.
  assert with_call(open.admission, other, "other", fn() { Ok("completed") })
    == Ok("completed")
}

pub fn a_lease_that_dies_stops_its_sessions_work_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let worker_ended = ends(running.worker)
  let coordinator_ended = ends(running.coordinator)
  stop(open.lease)
  worker_ended()
  coordinator_ended()
  assert reply(running) == uncertain("admission owner ended")
  caller_ends_normally(running)
}

pub fn ordinary_completion_preserves_its_result_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let worker_ended = ends(running.worker)
  let coordinator_ended = ends(running.coordinator)
  process.send(running.finish, Nil)
  assert reply(running) == Ok("completed")
  caller_ends_normally(running)
  worker_ended()
  coordinator_ended()
}

// --- Admission ---

pub fn admission_refuses_missing_duplicate_and_cancelled_calls_test() -> Nil {
  use open <- isolated
  let must_not_run = fn() { Ok("unadmitted work ran") }
  let id = "admission"
  assert with_call(open.admission, open.session, id, must_not_run)
    == Error(missing)
  assert calls.begin(open.admission, open.session, "a b")
    == Error("invalid image generation call_id")
  assert calls.begin(open.admission, open.session, id) == Ok(Nil)
  assert calls.begin(open.admission, open.session, id) == Error(unavailable)
  let assert Ok(Nil) = calls.cancel(open.admission, open.session, id)
  let assert Ok(Nil) = calls.cancel(open.admission, open.session, id)
  assert with_call(open.admission, open.session, id, must_not_run)
    == Error(missing)
}

pub fn admission_refuses_a_session_no_lease_holds_test() -> Nil {
  use open <- isolated
  assert calls.begin(open.admission, session(), "unleased")
    == Error(unavailable)
}

/// Identity belongs to the admission handle, not a process-wide owner.
pub fn admissions_do_not_share_calls_test() -> Nil {
  use open <- isolated
  let other = admit()
  albedo_protect.finally(
    fn() {
      let _ = lease(other.admission, open.session)
      assert calls.begin(open.admission, open.session, "shared") == Ok(Nil)
      assert calls.begin(other.admission, open.session, "shared") == Ok(Nil)
      assert calls.cancel(other.admission, open.session, "shared") == Ok(Nil)
      assert with_call(open.admission, open.session, "shared", fn() {
          Ok("completed")
        })
        == Ok("completed")
    },
    other.stop,
  )
}

fn await_restarted_gate(
  admission: calls.Admission(String),
  previous: Pid,
  deadline_ms: Int,
) -> Pid {
  let assert Ok(pid) =
    poll.until_deadline(deadline_ms, 5, fn() {
      case calls.gate_pid(admission) {
        Ok(pid) if pid != previous -> Ok(pid)
        _ -> Error(Nil)
      }
    })
  track(pid)
}

pub fn gate_restart_recovers_active_session_lease_test() -> Nil {
  use open <- isolated
  let running = start(open)
  let old_gate = running.gate
  let worker_ended = ends(running.worker)
  let deadline = poll.deadline(10_000)
  stop(old_gate)
  worker_ended()
  assert reply(running) == uncertain("admission owner ended")
  caller_ends_normally(running)

  let new_gate = await_restarted_gate(open.admission, old_gate, deadline)
  assert process.is_alive(open.lease)
  assert poll.eventually_by(deadline, 5, fn() {
    list.contains(monitors(new_gate), open.lease)
  })
  assert calls.begin(open.admission, open.session, "after-restart") == Ok(Nil)
  assert with_call(open.admission, open.session, "after-restart", fn() {
      Ok("recovered")
    })
    == Ok("recovered")
}

/// Regression: once supervision gave up on the admission, its gate never
/// returned, and each lease looked for it every few milliseconds until its
/// composition closed. A lease now monitors the admission's owner, which
/// exits with the supervision tree, and stops looking then. A process that
/// takes the gate's name afterwards stands in for a gate: a lease still
/// looking would find and monitor it within a few of its retries.
pub fn a_lease_stops_looking_for_a_gate_once_supervision_gives_up_test() -> Nil {
  use open <- isolated
  let owner: Pid = coerce(element(3, open.admission))
  let owner_ended = process.monitor(owner)
  exhaust_restarts(open.admission, owner_ended)
  let impostor = track(process.spawn_unlinked(process.sleep_forever))
  let assert Ok(Nil) =
    process.register(impostor, coerce(element(2, open.admission)))
  assert !poll.eventually(100, 5, fn() {
    assert process.is_alive(open.lease)
    list.contains(monitors(open.lease), impostor)
  })
}

/// Kill each gate the supervisor restarts until it gives up and its owner
/// exits.
fn exhaust_restarts(
  admission: calls.Admission(String),
  owner_ended: process.Monitor,
) -> Nil {
  let owner =
    process.new_selector()
    |> process.select_specific_monitor(owner_ended, fn(_) { Nil })
  assert poll.eventually(4000, 2, fn() {
    case process.selector_receive(owner, 0) {
      Ok(Nil) -> True
      Error(Nil) -> {
        case calls.gate_pid(admission) {
          Ok(pid) -> process.kill(pid)
          Error(Nil) -> Nil
        }
        False
      }
    }
  })
}

pub fn the_session_cap_releases_cancelled_slots_test() -> Nil {
  use open <- isolated
  let ids = list.map([1, 2, 3, 4, 5, 6, 7, 8], int.to_string)
  list.each(ids, fn(id) {
    assert calls.begin(open.admission, open.session, id) == Ok(Nil)
  })
  let assert Error(_) = calls.begin(open.admission, open.session, "ninth")
  let #(other, _) = held(open)
  assert calls.begin(open.admission, other, "ninth") == Ok(Nil)
  let assert Ok(Nil) = calls.cancel(open.admission, open.session, "1")
  assert calls.begin(open.admission, open.session, "ninth") == Ok(Nil)
}

/// A cancel that reached the gate holds the call's slot until the
/// coordinator, suspended with a run queued, has ended.
pub fn queued_run_cancellation_retains_capacity_until_termination_test() -> Nil {
  use open <- isolated
  let id = "queued"
  assert calls.begin(open.admission, open.session, id) == Ok(Nil)
  let assert Ok(call) = calls.claim(open.admission, open.session, id)
  let coordinator: Pid = track(element(4, call))
  let runs: Subject(#(Atom, Pid, Subject(Work), fn() -> Work)) =
    element(5, call)
  assert suspend(coordinator)
  albedo_protect.finally(
    fn() {
      // Queue a run first, while the coordinator cannot consume it.
      let test_owner = process.self()
      let workers = process.new_subject()
      process.send(
        runs,
        #(atom.create("run"), process.self(), process.new_subject(), fn() {
          process.send(workers, process.self())
          let monitor = process.monitor(test_owner)
          let assert Ok(Nil) =
            process.new_selector()
            |> process.select_specific_monitor(monitor, fn(_) { Nil })
            |> process.selector_receive(60_000)
          Ok("completed")
        }),
      )
      let cancelled = process.new_subject()
      let canceller =
        track(
          process.spawn_unlinked(fn() {
            let assert Ok(Nil) =
              process.new_selector()
              |> process.select_other(fn(_) { Nil })
              |> process.selector_receive(60_000)
            let assert Ok(Nil) = calls.cancel(open.admission, open.session, id)
            process.send(cancelled, Nil)
          }),
        )
      let _ = trace(canceller, True, [atom.create("receive")])
      raw_send(canceller, atom.create("go"))
      await_cancel_reply(canceller, coordinator, 2000)
      let _ = trace(canceller, False, [atom.create("receive")])
      // Cancellation has reached the gate, but cleanup cannot yet finish.
      assert process.is_alive(canceller)
      list.each([1, 2, 3, 4, 5, 6, 7], fn(n) {
        assert calls.begin(open.admission, open.session, int.to_string(n))
          == Ok(Nil)
      })
      let assert Error(_) =
        calls.begin(open.admission, open.session, "overflow")
      assert resume(coordinator)
      let assert Ok(Nil) = process.receive(cancelled, 10_000)
      assert !process.is_alive(coordinator)
      case process.receive(workers, 0) {
        Ok(worker) -> {
          assert !process.is_alive(worker)
        }
        Error(Nil) -> Nil
      }
      assert calls.begin(open.admission, open.session, "replacement") == Ok(Nil)
    },
    fn() { albedo_protect.rescue(fn() { resume(coordinator) }) },
  )
}

/// Waits until `canceller` received the gate's answer naming `coordinator`.
fn await_cancel_reply(canceller: Pid, coordinator: Pid, within: Int) -> Nil {
  let assert Ok(message) =
    process.new_selector()
    |> process.select_other(fn(message) { message })
    |> process.selector_receive(within)
  let names = {
    use tag <- decode.field(0, atom.decoder())
    use from <- decode.field(1, decode.dynamic)
    use kind <- decode.field(2, atom.decoder())
    use payload <- decode.field(3, decode.at([1], decode.dynamic))
    decode.success(#(tag, from, kind, payload))
  }
  let answered = case decode.run(message, names) {
    Ok(#(tag, from, kind, payload)) ->
      tag == atom.create("trace")
      && coerce(from) == canceller
      && kind == atom.create("receive")
      && answer_names(payload, coordinator)
    Error(_) -> False
  }
  case answered {
    True -> Nil
    False -> await_cancel_reply(canceller, coordinator, within)
  }
}

/// Whether `payload` is `Ok(call)` for `coordinator`'s call.
fn answer_names(payload: Dynamic, coordinator: Pid) -> Bool {
  let call = {
    use tag <- decode.field(0, atom.decoder())
    use call <- decode.field(1, decode.dynamic)
    decode.success(#(tag, call))
  }
  case decode.run(payload, call) {
    Ok(#(tag, call)) ->
      tag == atom.create("ok")
      && string.inspect(element(4, call)) == string.inspect(coordinator)
    Error(_) -> False
  }
}

pub fn call_ids_reject_terminal_newlines_test() -> Nil {
  list.each(
    [
      "",
      "abc\n",
      "abc\r\n",
      "a b",
      "é",
      coerce(<<233>>),
      string.repeat("a", 129),
    ],
    fn(id) {
      assert !calls.valid_id(id)
    },
  )
  assert calls.valid_id("aZ09_-")
  assert calls.valid_id(string.repeat("a", 128))
}

pub fn cancel_returns_errors_instead_of_panicking_test() -> Nil {
  use open <- isolated
  let id = "stalled"
  assert calls.begin(open.admission, open.session, id) == Ok(Nil)
  let assert [coordinator] = coordinators(open)
  assert suspend(coordinator)
  albedo_protect.finally(
    fn() {
      assert calls.cancel_within(open.admission, open.session, id, 20)
        == Error("image cancellation timed out")
      assert process.is_alive(coordinator)
      assert resume(coordinator)
      assert calls.cancel(open.admission, open.session, id) == Ok(Nil)
    },
    fn() { albedo_protect.rescue(fn() { resume(coordinator) }) },
  )

  open.stop()
  assert calls.cancel(open.admission, open.session, "gone")
    == Error("image cancellation unavailable")
}
