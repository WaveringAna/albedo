//// A slow kernel stop must not block other sessions or let a second kernel
//// boot for the same session, and a stop that cannot be confirmed keeps the
//// kernel owned until a retry ends it.
////
//// The runtime opens kernels through a test opener (`start_with_options`)
//// that hands back real drivers with no kernel behind them, so the test can
//// suspend one and hold its stop at will. Its sessions have no conversation
//// rows, so preparing them keys no saved settings. E2E reached this by
//// suspending a real kernel's driver through an inspected daemon.

import albedo/assembly/composition/extensions
import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/kernel_link_fixture
import albedo/runtime
import albedo/runtime/boot/kernels
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_clock
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/store
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

@external(erlang, "erlang", "suspend_process")
fn suspend(pid: Pid) -> Bool

@external(erlang, "erlang", "resume_process")
fn resume_process(pid: Pid) -> Bool

@external(erlang, "erlang", "process_info")
fn process_info(pid: Pid, item: Atom) -> #(Atom, List(Dynamic))

/// A message read from a mailbox, as the type its sender used.
@external(erlang, "gleam@function", "identity")
fn coerce(value: a) -> b

fn resume(pid: Pid) -> Nil {
  let _ = albedo_protect.rescue(fn() { resume_process(pid) })
  Nil
}

fn detached_kernel() -> Pid {
  process.spawn_unlinked(fn() {
    driver_owner.serve(driver.detached(
      process.self(),
      kernel_link_fixture.new(),
      fn(_, _) { "{}" },
      "stop-test",
    ))
  })
}

fn host() -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config([], []),
      runtime.Options(
        ..runtime.default_options(),
        spares: 0,
        open_kernel: fn(owner, id, cached, _spare) {
          Ok(kernels.session_over(
            owner,
            id,
            cached,
            detached_kernel(),
            runtime_state.Fresh([], None, False, None),
          ))
        },
      ),
    )
  session_fixture.initialise(host)
  host
}

/// The process whose stop waits, unread, in the suspended driver's mailbox.
fn queued_stop(kernel: Pid) -> Pid {
  let deadline = albedo_clock.monotonic_ms() + 30_000
  await_stop(kernel, deadline)
}

fn await_stop(kernel: Pid, deadline: Int) -> Pid {
  let tag = atom.to_dynamic(atom.create("albedo_kernel"))
  let found =
    poll.until_deadline(deadline, 5, fn() {
      process_info(kernel, atom.create("messages")).1
      |> list.find_map(fn(message) {
        case
          decode.run(message, {
            use sent_to <- decode.field(0, decode.dynamic)
            use request <- decode.field(1, decode.dynamic)
            decode.success(#(sent_to, request))
          })
        {
          Ok(#(sent_to, request)) if sent_to == tag ->
            case coerce(request) {
              driver.Stop(reply:) -> process.subject_owner(reply)
              _ -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
    })
  case found {
    Ok(caller) -> caller
    Error(Nil) ->
      panic as {
        "the stop never reached the kernel: "
        <> string.inspect(process_info(kernel, atom.create("messages")).1)
      }
  }
}

type Action {
  Delete
  ResetKernel
  ForgetSession
}

fn stop(
  host: runtime.Runtime,
  id: String,
  action: Action,
) -> Result(Nil, String) {
  case action {
    Delete -> runtime.delete_session(host, id)
    ResetKernel -> Ok(runtime.reset_session(host, id))
    ForgetSession -> Ok(runtime.forget_session(host, id))
  }
}

/// A session's kernel, opened and settled: the runtime's own calls to a new
/// kernel (whether it is stale, for one) are answered, so suspending it
/// holds only what the test sends next. A runtime read is a barrier for the
/// runtime's work, and a call to the driver for the driver's.
fn opened(host: runtime.Runtime, id: String, workspace: String) -> Pid {
  let assert Ok(session) = runtime.open_session(host, id, workspace)
  let _ = runtime.observe_loaded(host, id, 5000)
  let _ = driver.stale(session.kernel)
  session.kernel
}

fn await_down(pid: Pid) -> Bool {
  let monitor = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(10_000)
  == Ok(Nil)
}

/// While one session's kernel cannot confirm its stop, the runtime still
/// answers reads and boots other sessions, holds a reopen of that session
/// until the stop ends, then boots it a new kernel. For each way a session
/// lets its kernel go.
pub fn a_slow_stop_blocks_only_its_own_session_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  list.each([Delete, ResetKernel, ForgetSession], fn(action) {
    let workspace = scratch.directory("runtime-workspace-")
    let host = host()
    let described = string.inspect(action)
    let kernel = opened(host, "slow", workspace)
    let assert True = suspend(kernel)
    let stopped = process.new_subject()
    process.spawn_unlinked(fn() {
      process.send(stopped, stop(host, "slow", action))
    })
    let _ = queued_stop(kernel)
    assert result.is_ok(runtime.observe_loaded(host, "other", 1000))
      as described
    let other = process.new_subject()
    process.spawn_unlinked(fn() {
      process.send(other, runtime.open_session(host, "other", workspace))
    })
    let assert Ok(Ok(_)) = process.receive(other, 10_000) as described
    let replacement = process.new_subject()
    runtime.open_session_async(host, "slow", workspace, process.send(
      replacement,
      _,
    ))
    // A later observation is a barrier: the runtime has taken the open.
    let _ = runtime.observe_loaded(host, "other", 1000)
    assert process.receive(replacement, 0) == Error(Nil) as described
    resume(kernel)
    let assert Ok(Ok(Nil)) = process.receive(stopped, 15_000) as described
    let assert Ok(Ok(new)) = process.receive(replacement, 15_000) as described
    assert await_down(kernel) as described
    assert new.kernel != kernel && runtime.alive(new) as described
    runtime.stop(host)
    scratch.cleanup(workspace)
  })
}

/// A stop whose worker dies before the kernel answers is reported as
/// failed, keeps the kernel held so the session cannot boot a second one,
/// and a retry once the kernel is gone succeeds.
pub fn an_unconfirmed_stop_keeps_the_kernel_owned_until_a_retry_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let workspace = scratch.directory("runtime-workspace-")
  let host = host()
  let kernel = opened(host, "held", workspace)
  let assert True = suspend(kernel)
  let failed = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(failed, runtime.delete_session(host, "held"))
  })
  let worker = queued_stop(kernel)
  process.kill(worker)
  let assert Ok(Error(_)) = process.receive(failed, 5000)
  assert list.any(runtime.held_kernels(host), fn(held) { held.0 == "held" })
  let assert Error(_) = runtime.open_session(host, "held", workspace)
  resume(kernel)
  assert await_down(kernel)
  assert runtime.delete_session(host, "held") == Ok(Nil)
  runtime.stop(host)
  scratch.cleanup(workspace)
}

/// A reset whose caller gave up waiting (its reply budget expired while the
/// store was held) is still carried out, in order: the kernel opened before
/// it is stopped, and the open after it boots a new one.
pub fn an_expired_reset_still_runs_before_the_next_open_test_() -> albedo_property.Timed {
  use <- albedo_property.within(90)
  let workspace = scratch.directory("runtime-workspace-")
  let host = host()
  let writer = store.owner(runtime.ledger(host))
  let assert True = suspend(writer)
  let first = process.new_subject()
  runtime.open_session_async(host, "fifo", workspace, process.send(first, _))
  let _ = runtime.loaded_sessions(host)
  let expired = process.new_subject()
  let after = process.new_subject()
  process.spawn_unlinked(fn() {
    let done = process.new_subject()
    let gave_up =
      albedo_protect.rescue(fn() { runtime.reset_session(host, "fifo") })
      |> result.is_error
    runtime.open_session_async(host, "fifo", workspace, process.send(after, _))
    process.send(expired, #(gave_up, done))
    let _ = process.receive(done, 30_000)
    Nil
  })
  let assert Ok(#(True, done)) = process.receive(expired, 15_000)
    as "the reset's caller did not give up while the store was held"
  let _ = runtime.loaded_sessions(host)
  resume(writer)
  let assert Ok(Ok(old)) = process.receive(first, 15_000)
  let assert Ok(Ok(new)) = process.receive(after, 15_000)
  process.send(done, Nil)
  assert !runtime.alive(old)
  assert runtime.alive(new)
  runtime.stop(host)
  scratch.cleanup(workspace)
}
