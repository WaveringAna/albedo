//// Scheduler and runtime death lose prepared resources in ways no daemon
//// request can time: a composition worker killed between allocation and
//// delivery, a runtime killed with a result queued, a reload application
//// killed mid-rebind. These tests drive the real runtime actor with a
//// synthetic owned extension on the real worker helper and assert that the
//// resource process itself ends, or survives, as the ownership contract
//// requires. E2E cannot kill the runtime or a scheduler worker at a gate.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/kernel as python
import albedo/kernel/link
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/boot
import albedo/runtime/boot/kernels
import albedo/runtime/ownership_support
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/peers
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/worker
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should

/// What a preparation reports to the test: the resource process an owned
/// plugin started, the preparation process that started it, and each time a
/// gated callback reaches its gate.
type Note {
  Started(label: String, preparer: Pid, resource: Pid)
  Entered(label: String)
}

fn answering(name: String) -> extension.Tool {
  tool.text(
    name,
    "answers",
    False,
    [],
    [],
    decode.success(Nil),
    "usage",
    fn(_, _) { Ok("answered") },
  )
}

/// An owned extension on the real worker helper. Its resource is the worker
/// process itself, named by its inbox. When `gate` is given, preparation
/// reports the resource and then waits at the gate before returning.
fn owned(
  label: String,
  notes: Subject(Note),
  gate: Option(Subject(Nil)),
) -> extension.Extension {
  extension.Extension(
    label,
    "owned resource under test",
    [],
    [
      extension.OwnedManagedPlugin(fn(preparation) {
        let owner = preparation.owner
        use started <- result.map(
          worker.start(owner, serve, 5000)
          |> result.replace_error("the owned worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(notes, Started(label, process.self(), resource))
        case gate {
          Some(release) -> {
            ownership_support.await_gate(release)
          }
          None -> Nil
        }
        Some(extension.owned(
          extension.Managed(..extension.empty(), tools: [answering(label)]),
          started.adopt,
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn serve(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(_) -> serve(running)
    Error(Nil) -> Nil
  }
}

/// An extension whose context load waits at a gate, so composition is still
/// under way after an earlier extension has prepared its resource.
fn context_gate(
  label: String,
  notes: Subject(Note),
  release: Subject(Nil),
) -> extension.Extension {
  extension.Extension(
    label,
    "gated context",
    [],
    [
      extension.ContextPlugin(fn(_) {
        process.send(notes, Entered(label))
        ownership_support.await_gate(release)
        Ok("")
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn broken(label: String) -> extension.Extension {
  extension.Extension(
    label,
    "refuses to prepare",
    [],
    [
      extension.OwnedManagedPlugin(fn(_) { Error("prepare refused") }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn host(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, default_enabled),
    )
  session_fixture.initialise(host)
  host
}

/// Start a runtime the test may kill. Actor startup links the runtime to
/// its starter, so an unlinked starter that exits normally leaves the test
/// unlinked and free to kill the runtime.
fn killable_host(
  installed: List(extension.Extension),
  default_enabled: List(String),
) -> runtime.Runtime {
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(reply, host(installed, default_enabled))
  })
  let assert Ok(host) = process.receive(reply, 10_000)
  host
}

fn runtime_pid(host: runtime.Runtime) -> Pid {
  let assert Ok(pid) = process.subject_owner(host.subject)
  pid
}

fn await_started(notes: Subject(Note)) -> #(String, Pid, Pid) {
  let assert Ok(Started(label, preparer, resource)) =
    process.receive(notes, 10_000)
  #(label, preparer, resource)
}

fn await_entered(notes: Subject(Note), label: String) -> Nil {
  let assert Ok(Entered(entered)) = process.receive(notes, 10_000)
  entered |> should.equal(label)
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  Nil
}

fn prepare_async(
  host: runtime.Runtime,
  id: String,
  workspace: String,
  reply: Subject(Result(runtime.Prepared, python.Error)),
) -> Nil {
  runtime.prepare_session_async(host, id, workspace, fn(outcome) {
    process.send(reply, outcome)
  })
}

/// First probe window: the runtime dies after one plugin's resource exists
/// and while the next plugin is still preparing. The resource watches the
/// runtime from birth, so it ends without its handle reaching the runtime
/// and without the preparation worker exiting first.
pub fn runtime_killed_during_preparation_ends_the_owned_resource_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host =
    killable_host(
      [owned("owned-a", notes, None), context_gate("gated", notes, release)],
      ["owned-a", "gated"],
    )
  let reply = process.new_subject()
  prepare_async(host, "victim", workspace, reply)
  let #(_, preparer, resource) = await_started(notes)
  await_entered(notes, "gated")
  // A store can stop while the preparation worker is inside an extension.
  assert store.close(runtime.ledger(host)) == Ok(Nil)
  process.kill(runtime_pid(host))
  await_down(resource)
  // The preparation worker was still at its gate when the resource ended.
  process.is_alive(preparer) |> should.be_true
  let monitor = process.monitor(preparer)
  process.send(release, Nil)
  assert process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down.reason })
    |> process.selector_receive(10_000)
    == Ok(process.Normal)
  scratch.cleanup(workspace)
}

/// Second probe window: the worker has computed, sent its result, and waits
/// for settlement while the runtime cannot receive. Killing the runtime
/// then ends both the worker and its unadopted resource.
pub fn runtime_killed_with_a_queued_result_ends_worker_and_resource_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let gate = ownership_support.new_gate()
  let host = killable_host([owned("owned-a", notes, Some(gate))], ["owned-a"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let reply = process.new_subject()
  prepare_async(host, "queued", workspace, reply)
  let #(_, worker, resource) = await_started(notes)
  // The worker is admitted and preparing. From here the runtime handles
  // nothing until the test kills it, so the finished result stays queued.
  ownership_support.suspend(runtime_pid(host))
  ownership_support.release_and_await_finished(worker, runtime_pid(host), fn() {
    process.send(gate, Nil)
  })
  process.is_alive(resource) |> should.be_true
  process.is_alive(worker) |> should.be_true
  process.kill(runtime_pid(host))
  await_down(resource)
  await_down(worker)
}

/// The preparation worker is killed after its first plugin started a
/// resource and the second is still preparing. The resource ends with its
/// preparer, the waiting command fails, the scheduler admits new work, and
/// a normal stop still completes.
pub fn killed_compose_worker_fails_waiters_and_frees_the_scheduler_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host =
    host(
      [owned("owned-a", notes, None), context_gate("gated", notes, release)],
      ["owned-a", "gated"],
    )
  let reply = process.new_subject()
  prepare_async(host, "lost", workspace, reply)
  let #(_, worker, resource) = await_started(notes)
  await_entered(notes, "gated")
  process.kill(worker)
  await_down(resource)
  let assert Ok(Error(_)) = process.receive(reply, 10_000)
  // The scheduler has its slot back: another session composes and answers.
  let second = process.new_subject()
  prepare_async(host, "next", workspace, second)
  let #(_, _, second_resource) = await_started(notes)
  await_entered(notes, "gated")
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(second, 10_000)
  runtime.stop(host)
  await_down(second_resource)
  scratch.cleanup(workspace)
}

/// A finished result the runtime has already settled, or never tracked,
/// must not be handled twice. The forged copy below carries the accepted
/// composition itself: handling its payload the stale way would close the
/// live resource.
pub fn duplicate_finished_does_not_close_the_accepted_composition_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host = host([owned("owned-a", notes, None)], ["owned-a"])
  let reply = process.new_subject()
  prepare_async(host, "accepted", workspace, reply)
  let #(_, _, resource) = await_started(notes)
  let assert Ok(Ok(prepared)) = process.receive(reply, 10_000)
  let settled = process.new_subject()
  process.send(
    host.subject,
    runtime_state.Finished(
      reference.new(),
      runtime_state.Composed(
        "accepted",
        reference.new(),
        Ok(runtime_state.Cached(
          workspace,
          prepared.composition,
          prepared.instructions,
          prepared.context,
          None,
          None,
          [],
          peers.empty(),
          prepared.compaction_policy,
        )),
      ),
      settled,
    ),
  )
  // Untracked tickets are still acknowledged, so the sender never waits.
  let assert Ok(Nil) = process.receive(settled, 10_000)
  process.is_alive(resource) |> should.be_true
  let assert Ok(_) = runtime.peek_commands(host, "accepted", workspace)
  runtime.stop(host)
  await_down(resource)
  scratch.cleanup(workspace)
}

/// After adoption the preparer may exit normally and the resource stays;
/// the runtime's own death is what ends it.
pub fn runtime_killed_after_adoption_ends_the_owned_resource_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host = killable_host([owned("owned-a", notes, None)], ["owned-a"])
  let reply = process.new_subject()
  prepare_async(host, "adopted", workspace, reply)
  let #(_, preparer, resource) = await_started(notes)
  let assert Ok(Ok(_)) = process.receive(reply, 10_000)
  await_down(preparer)
  process.is_alive(resource) |> should.be_true
  process.kill(runtime_pid(host))
  await_down(resource)
  scratch.cleanup(workspace)
}

/// A reload whose candidate will not prepare keeps the saved desired
/// selection for a retry and keeps the loaded composition working. The
/// candidate's own resource, started before the failure, is closed.
pub fn failed_reload_preparation_keeps_desired_and_loaded_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host =
    host([owned("owned-a", notes, None), broken("broken")], ["owned-a"])
  session_fixture.create(host, "reloading", workspace)
  let assert Ok(_) = runtime.peek_commands(host, "reloading", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let assert runtime_state.ApplyFailed(_, _) =
    runtime.apply_change(
      host,
      "reloading",
      workspace,
      selection.SetSession("broken", True),
    )
  // The candidate prepared owned-a again before the failure closed it.
  let #(_, _, candidate_resource) = await_started(notes)
  await_down(candidate_resource)
  process.is_alive(loaded_resource) |> should.be_true
  let assert Ok(overrides) =
    selection.overrides(storage.host(runtime.ledger(host)), "reloading")
  list.contains(overrides, #("broken", True)) |> should.be_true
  // The loaded composition is the one already prepared, not a rebuild.
  let assert Ok(_) = runtime.peek_commands(host, "reloading", workspace)
  process.receive(notes, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
  await_down(loaded_resource)
  scratch.cleanup(workspace)
}

/// Composition-level cleanup also has to prevent runtime publication. A later
/// refusal must close the already adopted resource and the not-yet-adopted
/// resource, settle the request, and leave the session able to prepare again.
/// E2E cannot install a plugin that refuses this exact handoff.
pub fn partial_adoption_failure_publishes_nothing_and_allows_reprepare_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let refuser =
    extension.Extension(
      "refuser",
      "refuses runtime adoption",
      [],
      [
        extension.OwnedManagedPlugin(fn(preparation) {
          let owner = preparation.owner
          use started <- result.map(
            worker.start(owner, serve, 5000)
            |> result.replace_error("the owned worker did not start"),
          )
          let assert Ok(resource) = process.subject_owner(started.inbox)
          process.send(notes, Started("refuser", process.self(), resource))
          Some(extension.owned(
            extension.empty(),
            fn() { Error("adoption refused") },
            started.close,
          ))
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let host =
    killable_host(
      [owned("first", notes, None), refuser, owned("last", notes, None)],
      ["first", "refuser", "last"],
    )
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let assert Ok(_) = store.query(runtime.ledger(host), link.apply)
  session_fixture.create(host, "partial-adoption", workspace)
  let reply = process.new_subject()
  prepare_async(host, "partial-adoption", workspace, reply)
  let assert #("first", preparer, first) = await_started(notes)
  let assert #("refuser", _, refuser_resource) = await_started(notes)
  let assert #("last", _, last) = await_started(notes)
  let assert Ok(Error(_)) = process.receive(reply, 10_000)
  await_down(preparer)
  await_down(first)
  await_down(refuser_resource)
  await_down(last)
  let assert Ok(loaded) =
    runtime.observe_loaded(host, "partial-adoption", waiting: 5000)
  loaded.loaded_revision |> should.equal(None)
  loaded.kernel |> should.equal(None)
  process.receive(reply, 0) |> should.equal(Error(Nil))
  let assert Ok(_) =
    selection.record(
      runtime.ledger(host),
      "partial-adoption",
      selection.SetSession("refuser", False),
      [],
      [],
    )
  prepare_async(host, "partial-adoption", workspace, reply)
  let assert #("first", _, replacement_first) = await_started(notes)
  let assert #("last", _, replacement_last) = await_started(notes)
  let assert Ok(Ok(prepared)) = process.receive(reply, 10_000)
  runtime.tools(prepared)
  |> list.map(fn(item) { item.name })
  |> should.equal(["python", "first", "last"])
  process.is_alive(replacement_first) |> should.be_true
  process.is_alive(replacement_last) |> should.be_true
  runtime.stop(host)
  await_down(replacement_first)
  await_down(replacement_last)
}

/// The reload application worker is killed while its rebind waits on the
/// kernel. The adopted candidate becomes the loaded composition, the old
/// kernel is stopped and recorded as stopped, and the old composition is
/// closed once that stop confirms. No state pairs the old cache with the
/// candidate's routes.
pub fn killed_reload_application_publishes_the_candidate_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host =
    host([owned("owned-a", notes, None), owned("owned-b", notes, None)], [
      "owned-a",
    ])
  session_fixture.create(host, "applying", workspace)
  let assert Ok(session) = runtime.open_session(host, "applying", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let kernel = ownership_support.kernel_pid(session)
  ownership_support.suspend(kernel)
  let reply = process.new_subject()
  process.spawn_unlinked(fn() {
    process.send(
      reply,
      runtime.apply_change(
        host,
        "applying",
        workspace,
        selection.SetSession("owned-b", True),
      ),
    )
  })
  // The candidate composes and is adopted before the application starts.
  let #(_, _, candidate_a) = await_started(notes)
  let #(_, _, candidate_b) = await_started(notes)
  let worker = ownership_support.rebind_caller(kernel)
  process.kill(worker)
  let assert Ok(runtime_state.ApplyFailed(None, _)) =
    process.receive(reply, 30_000)
  ownership_support.await_cleanup_credits(host.admission, 1)
  ownership_support.resume(kernel)
  // The reconciliation stop closes the old composition after the kernel.
  await_down(loaded_resource)
  ownership_support.await_cleanup_credits(host.admission, 0)
  process.is_alive(candidate_a) |> should.be_true
  process.is_alive(candidate_b) |> should.be_true
  let assert Ok(loaded) =
    runtime.observe_loaded(host, "applying", waiting: 5000)
  loaded.kernel |> should.equal(None)
  // The loaded composition is the candidate: both tools beside python, no
  // kernel yet.
  let prepared_reply = process.new_subject()
  prepare_async(host, "applying", workspace, prepared_reply)
  let assert Ok(Ok(prepared)) = process.receive(prepared_reply, 10_000)
  runtime.tools(prepared)
  |> list.map(fn(tool) { tool.name })
  |> should.equal(["python", "owned-a", "owned-b"])
  // It boots a fresh kernel on the candidate instead of reviving the old.
  let assert Ok(reopened) = runtime.open_session(host, "applying", workspace)
  runtime.alive(reopened) |> should.be_true
  runtime.stop(host)
  await_down(candidate_a)
  await_down(candidate_b)
  scratch.cleanup(workspace)
}

/// The application has already rebound the kernel, but its result is queued
/// when the runtime dies. The reporting worker must retire that kernel and
/// candidate instead of waiting for an acknowledgment from a dead owner.
pub fn runtime_killed_with_a_queued_reload_result_retires_the_kernel_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host =
    killable_host(
      [owned("owned-a", notes, None), owned("owned-b", notes, None)],
      ["owned-a"],
    )
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  session_fixture.create(host, "orphaned-reload", workspace)
  let assert Ok(session) =
    runtime.open_session(host, "orphaned-reload", workspace)
  let #(_, _, loaded_resource) = await_started(notes)
  let kernel = ownership_support.kernel_pid(session)
  ownership_support.suspend(kernel)
  process.spawn_unlinked(fn() {
    // The public call may fail on owner death before the orphan sends its
    // reply. The resource assertions below establish the cleanup outcome.
    let _ =
      albedo_protect.attempt(fn() {
        runtime.apply_change(
          host,
          "orphaned-reload",
          workspace,
          selection.SetSession("owned-b", True),
        )
      })
    Nil
  })
  let #(_, _, candidate_a) = await_started(notes)
  let #(_, _, candidate_b) = await_started(notes)
  let worker = ownership_support.rebind_caller(kernel)
  ownership_support.suspend(runtime_pid(host))
  ownership_support.release_and_await_finished(worker, runtime_pid(host), fn() {
    ownership_support.resume(kernel)
  })
  process.kill(runtime_pid(host))
  await_down(worker)
  await_down(kernel)
  await_down(loaded_resource)
  await_down(candidate_a)
  await_down(candidate_b)
}

/// Without any fault, preparation resources survive the kernel leaving and
/// coming back, and end when their composition is forgotten or the runtime
/// stops.
pub fn release_reset_reopen_forget_and_stop_close_at_the_right_time_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host = host([owned("owned-a", notes, None)], ["owned-a"])
  let assert Ok(_) = runtime.open_session(host, "steady", workspace)
  let #(_, _, resource) = await_started(notes)
  runtime.reset_session(host, "steady")
  process.is_alive(resource) |> should.be_true
  let assert Ok(reopened) = runtime.open_session(host, "steady", workspace)
  runtime.alive(reopened) |> should.be_true
  process.is_alive(resource) |> should.be_true
  // Neither the reset nor the reopen composed the session again.
  process.receive(notes, 0) |> should.equal(Error(Nil))
  runtime.forget_session(host, "steady")
  await_down(resource)
  // A later session composes fresh resources; stopping the runtime ends
  // those through the same close.
  let assert Ok(_) = runtime.peek_commands(host, "second", workspace)
  let #(_, _, second_resource) = await_started(notes)
  runtime.stop(host)
  await_down(second_resource)
  scratch.cleanup(workspace)
}

pub fn an_unknown_spare_allocation_retains_budget_without_blocking_stop_test() -> Nil {
  ownership_support.unknown_spare_budget()
}

fn read_runtime_state(owner: Pid) -> runtime_state.State {
  ownership_support.runtime_state(owner)
}

/// Different generations can retire resources for the same session. The
/// session cleanup map has one entry, but every monitored stop consumes a
/// worker until it settles. E2E cannot place these generations at one gate.
pub fn concurrent_retirements_of_one_session_keep_the_stop_bound_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let host = killable_host([], [])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let initial = read_runtime_state(runtime_pid(host))
  ownership_support.suspend(runtime_pid(host))
  let started = process.new_subject()
  let requests =
    list.repeat(Nil, 3)
    |> list.map(fn(_) {
      runtime_state.StopKernel("retiring", reference.new(), fn() {
        let release = process.new_subject()
        process.send(started, release)
        process.receive_forever(release)
        Ok(Nil)
      })
    })
  let state =
    runtime_state.State(
      ..initial,
      waiting: requests,
      stopping: dict.from_list([
        #(
          "retiring",
          dict.from_list([
            #(
              reference.new(),
              runtime_state.Stopping(
                reference.new(),
                runtime_state.RetireKernel,
                [],
                None,
                None,
              ),
            ),
          ]),
        ),
      ]),
    )
    |> boot.boot_next
  // Two cleanup workers may run even when public workers are saturated.
  dict.size(state.working) |> should.equal(2)
  list.length(state.waiting) |> should.equal(1)
  let again = boot.boot_next(state)
  dict.size(again.working) |> should.equal(2)
  process.kill(runtime_pid(host))
  list.repeat(Nil, 2)
  |> list.each(fn(_) {
    let assert Ok(release) = process.receive(started, 5000)
    process.send(release, Nil)
  })
  dict.values(again.working)
  |> list.each(fn(work) { await_down(work.pid) })
}

/// The real runtime is suspended, so none of its queue checks can run.
/// Producer reservations must still refuse a burst and settle every callback.
pub fn cleanup_intents_retain_their_bounded_preparation_slots_test() -> Nil {
  ownership_support.cleanup_anchor_bound()
}

pub fn owner_teardown_during_cancellation_does_not_crash_its_caller_test() -> Nil {
  ownership_support.teardown_during_cancel()
}

pub fn relay_requester_death_withdraws_without_runtime_probe_traffic_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([owned("gated", notes, Some(release))], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let requester =
    process.spawn_unlinked(fn() {
      let _ = runtime.prepare_session(host, "relay-death", workspace)
      Nil
    })
  let #(_, worker, resource) = await_started(notes)
  let admission_owner = admission.owner(host.admission)
  ownership_support.suspend(admission_owner)
  process.kill(requester)
  await_down(requester)
  // The relay wins while the admission owner cannot process its DOWN.
  ownership_support.await_cancelled(host.admission)
  ownership_support.resume(admission_owner)
  // No runtime request repairs withdrawal before the worker monitor fires.
  await_down(worker)
  await_down(resource)
  runtime.stop(host)
}

pub fn requester_death_keeps_a_deferred_restart_intent_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([owned("gated", notes, Some(release))], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let opened = process.new_subject()
  runtime.open_session_async(host, "restart-intent", workspace, process.send(
    opened,
    _,
  ))
  let _ = await_started(notes)
  let requester =
    process.spawn_unlinked(fn() {
      runtime.restart_session_async(host, "restart-intent", fn(_) { Nil })
      process.receive_forever(process.new_subject())
    })
  ownership_support.await_deferred(host, "restart-intent")
  process.kill(requester)
  await_down(requester)
  ownership_support.admission_barrier(host)
  process.send(release, Nil)
  let assert Ok(Ok(before)) = process.receive(opened, 10_000)
  let assert Ok(after) = runtime.open_session(host, "restart-intent", workspace)
  {
    ownership_support.kernel_pid(before) != ownership_support.kernel_pid(after)
  }
  |> should.be_true
  await_down(ownership_support.kernel_pid(before))
  runtime.stop(host)
}

pub fn ingress_is_bounded_before_the_runtime_can_receive_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let host = killable_host([], [])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  ownership_support.suspend(runtime_pid(host))
  let attempts =
    list.repeat(Nil, 1000)
    |> list.map(fn(_) {
      runtime.prepare_session_request(host, "bounded", workspace, process.send(
        replies,
        _,
      ))
    })
  let tickets = list.filter_map(attempts, fn(outcome) { outcome })
  { list.length(tickets) < list.length(attempts) } |> should.be_true
  {
    ownership_support.submitted_count(runtime_pid(host)) <= list.length(tickets)
  }
  |> should.be_true
  list.each(tickets, runtime.cancel_request_ticket)
  ownership_support.resume(runtime_pid(host))
  list.each(attempts, fn(_) {
    let assert Ok(Error(_)) = process.receive(replies, 10_000)
    Nil
  })
  ownership_support.admission_barrier(host)
  process.receive(replies, 0) |> should.equal(Error(Nil))
  let next = process.new_subject()
  prepare_async(host, "after-burst", workspace, next)
  let assert Ok(Ok(_)) = process.receive(next, 10_000)
  runtime.stop(host)
}

pub fn cancelling_active_preparation_ends_resources_and_answers_once_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host =
    killable_host(
      [
        owned("owned-a", notes, None),
        context_gate("gated", notes, release),
      ],
      ["owned-a", "gated"],
    )
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  let assert Ok(ticket) =
    runtime.prepare_session_request(
      host,
      "cancel-active",
      workspace,
      process.send(replies, _),
    )
  let #(_, worker, resource) = await_started(notes)
  await_entered(notes, "gated")
  runtime.cancel_request_ticket(ticket)
  let assert Ok(Error(_)) = process.receive(replies, 10_000)
  await_down(worker)
  await_down(resource)
  ownership_support.admission_barrier(host)
  let assert Ok(unknown) =
    json.parse(
      runtime.admission_snapshot(host),
      decode.field("unconfirmed_credits", decode.int, decode.success),
    )
  { unknown > 0 } |> should.be_true
  process.receive(replies, 0) |> should.equal(Error(Nil))
  // A fresh request can prepare after the cancelled worker's monitored death.
  process.send(release, Nil)
  let next = process.new_subject()
  prepare_async(host, "cancel-active", workspace, next)
  let #(_, _, replacement) = await_started(notes)
  await_entered(notes, "gated")
  let assert Ok(Ok(_)) = process.receive(next, 10_000)
  runtime.stop(host)
  await_down(replacement)
}

pub fn cancelling_one_shared_requester_keeps_the_other_preparation_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host =
    killable_host(
      [owned("owned-a", notes, None), context_gate("gated", notes, release)],
      ["owned-a", "gated"],
    )
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let first = process.new_subject()
  let second = process.new_subject()
  let assert Ok(ticket) =
    runtime.prepare_session_request(host, "shared", workspace, process.send(
      first,
      _,
    ))
  let #(_, worker, resource) = await_started(notes)
  await_entered(notes, "gated")
  prepare_async(host, "shared", workspace, second)
  ownership_support.admission_barrier(host)
  runtime.cancel_request_ticket(ticket)
  let assert Ok(Error(_)) = process.receive(first, 10_000)
  ownership_support.admission_barrier(host)
  process.is_alive(worker) |> should.be_true
  process.is_alive(resource) |> should.be_true
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(second, 10_000)
  ownership_support.admission_barrier(host)
  process.receive(first, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
  await_down(resource)
}

pub fn cancellation_before_queued_result_settlement_retires_the_resource_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let gate = ownership_support.new_gate()
  let host = killable_host([owned("owned-a", notes, Some(gate))], ["owned-a"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  let assert Ok(ticket) =
    runtime.prepare_session_request(host, "late", workspace, process.send(
      replies,
      _,
    ))
  let #(_, worker, resource) = await_started(notes)
  ownership_support.suspend(runtime_pid(host))
  ownership_support.release_and_await_finished(worker, runtime_pid(host), fn() {
    process.send(gate, Nil)
  })
  runtime.cancel_request_ticket(ticket)
  let assert Ok(Error(_)) = process.receive(replies, 10_000)
  ownership_support.resume(runtime_pid(host))
  await_down(resource)
  ownership_support.admission_barrier(host)
  runtime.loaded_sessions(host) |> list.contains("late") |> should.be_false
  process.receive(replies, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
}

pub fn queued_requester_death_withdraws_before_preparation_starts_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  list.each(["one", "two", "three"], fn(id) {
    prepare_async(host, id, workspace, replies)
    await_entered(notes, "gated")
  })
  let submitted = process.new_subject()
  let abandoned_reply = process.new_subject()
  let requester =
    process.spawn_unlinked(fn() {
      let hold = process.new_subject()
      let outcome =
        runtime.prepare_session_request(
          host,
          "dead-requester",
          workspace,
          process.send(abandoned_reply, _),
        )
      process.send(submitted, outcome)
      process.receive_forever(hold)
    })
  let assert Ok(Ok(_)) = process.receive(submitted, 10_000)
  ownership_support.admission_barrier(host)
  process.kill(requester)
  await_down(requester)
  ownership_support.admission_barrier(host)
  process.send(release, Nil)
  list.each([1, 2, 3], fn(_) {
    let assert Ok(Ok(_)) = process.receive(replies, 10_000)
    Nil
  })
  ownership_support.admission_barrier(host)
  process.receive(notes, 0) |> should.equal(Error(Nil))
  process.receive(abandoned_reply, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
}

pub fn runtime_death_answers_accepted_preparation_once_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let reply = process.new_subject()
  prepare_async(host, "owner-death", workspace, reply)
  await_entered(notes, "gated")
  process.kill(runtime_pid(host))
  let assert Ok(Error(_)) = process.receive(reply, 10_000)
  await_down(admission.owner(host.admission))
  process.receive(reply, 0) |> should.equal(Error(Nil))
  process.send(release, Nil)
}

pub fn saturated_preparation_ingress_does_not_drop_owned_cleanup_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let host = killable_host([owned("owned-a", notes, None)], ["owned-a"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let ready = process.new_subject()
  prepare_async(host, "retained", workspace, ready)
  let #(_, _, resource) = await_started(notes)
  let assert Ok(Ok(_)) = process.receive(ready, 10_000)
  ownership_support.suspend(runtime_pid(host))
  let replies = process.new_subject()
  let attempts =
    list.repeat(Nil, 1000)
    |> list.map(fn(_) {
      runtime.prepare_session_request(host, "queued", workspace, process.send(
        replies,
        _,
      ))
    })
  runtime.forget_session_async(host, "retained")
  list.filter_map(attempts, fn(outcome) { outcome })
  |> list.each(runtime.cancel_request_ticket)
  ownership_support.resume(runtime_pid(host))
  await_down(resource)
  list.each(attempts, fn(_) {
    let assert Ok(Error(_)) = process.receive(replies, 10_000)
    Nil
  })
  ownership_support.await_stopped(host, "retained")
  runtime.loaded_sessions(host) |> list.contains("retained") |> should.be_false
  runtime.stop(host)
}

pub fn observations_progress_while_all_preparation_workers_are_gated_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  list.each(["observing-one", "observing-two", "observing-three"], fn(id) {
    session_fixture.create(host, id, workspace)
    prepare_async(host, id, workspace, replies)
    await_entered(notes, "gated")
  })
  session_fixture.create(host, "reader", workspace)
  let assert Ok(_) = runtime.observe_catalog(host, workspace, "reader")
  // No preparation can finish until this explicit release.
  process.receive(replies, 0) |> should.equal(Error(Nil))
  process.send(release, Nil)
  list.each([1, 2, 3], fn(_) {
    let assert Ok(Ok(_)) = process.receive(replies, 10_000)
    Nil
  })
  runtime.stop(host)
}

/// A remote session's preparation can wait on a slow host for many seconds,
/// so a composition read answers from what is loaded instead of waiting.
pub fn composition_read_answers_while_its_session_is_prepared_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let prepared = process.new_subject()
  session_fixture.create(host, "preparing", workspace)
  prepare_async(host, "preparing", workspace, prepared)
  await_entered(notes, "gated")
  let read = process.new_subject()
  process.spawn(fn() {
    process.send(
      read,
      runtime.observe_composition(host, workspace, "preparing"),
    )
  })
  let assert Ok(Ok(observed)) = process.receive(read, 5000)
  observed.loaded_revision |> should.equal(None)
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(prepared, 10_000)
  let assert Ok(observed) =
    runtime.observe_composition(host, workspace, "preparing")
  observed.loaded_revision |> should.equal(Some(observed.desired_revision))
  runtime.stop(host)
}

pub fn shutdown_with_queued_preparations_settles_every_request_once_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  list.each(["shutdown-one", "shutdown-two", "shutdown-three"], fn(id) {
    prepare_async(host, id, workspace, replies)
    await_entered(notes, "gated")
  })
  prepare_async(host, "shutdown-queued", workspace, replies)
  ownership_support.admission_barrier(host)
  let stopped = process.new_subject()
  process.spawn_unlinked(fn() {
    runtime.stop(host)
    process.send(stopped, Nil)
  })
  ownership_support.await_shutdown(host)
  process.send(release, Nil)
  list.each([1, 2, 3, 4], fn(_) {
    let assert Ok(_) = process.receive(replies, 10_000)
    Nil
  })
  let assert Ok(Nil) = process.receive(stopped, 10_000)
  await_down(runtime_pid(host))
  await_down(admission.owner(host.admission))
  process.receive(replies, 0) |> should.equal(Error(Nil))
}

pub fn oversized_callback_is_refused_without_retaining_a_ticket_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let host = killable_host([], [])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  let payload = string.repeat("captured", 100_000)
  let outcome =
    runtime.prepare_session_request(host, "large", workspace, fn(outcome) {
      process.send(replies, #(string.code_unit_size(payload), outcome))
    })
  outcome |> should.equal(Error(admission.PayloadTooLarge))
  let assert Ok(#(_, Error(_))) = process.receive(replies, 5000)
  ownership_support.admission_barrier(host)
  process.receive(replies, 0) |> should.equal(Error(Nil))
  runtime.loaded_sessions(host) |> should.equal([])
  runtime.stop(host)
}

pub fn a_dead_requesters_deferred_reload_never_prepares_again_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  session_fixture.create(host, "deferred", workspace)
  let ready = process.new_subject()
  prepare_async(host, "deferred", workspace, ready)
  await_entered(notes, "gated")
  let requester =
    process.spawn_unlinked(fn() {
      let _ = runtime.apply_desired(host, "deferred", workspace)
      Nil
    })
  ownership_support.await_deferred(host, "deferred")
  process.kill(requester)
  await_down(requester)
  ownership_support.admission_barrier(host)
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(ready, 10_000)
  ownership_support.admission_barrier(host)
  process.receive(notes, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
}

/// An unrelated generation's success must not erase a failed retirement's
/// callback. This outcome ordering is not controllable through the daemon API.
pub fn late_cleanup_success_keeps_another_generations_failure_and_retry_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let host = killable_host([], [])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let assert Ok(_) = store.query(runtime.ledger(host), link.apply)
  let initial = read_runtime_state(runtime_pid(host))
  let permit = process.new_subject()
  let attempts = process.new_subject()
  let state =
    kernels.retire(initial, "late-cleanup", fn() {
      process.send(attempts, Nil)
      case process.receive(permit, 0) {
        Ok(_) -> Ok(Nil)
        Error(_) -> Error("cleanup has not confirmed termination")
      }
    })
  let assert [runtime_state.StopKernel(_, failed, run)] = state.waiting
  let assert Error(_) = run()
  let state =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "late-cleanup",
      failed,
      Error("unconfirmed"),
    )
  let state = kernels.retire(state, "late-cleanup", fn() { Ok(Nil) })
  let assert [runtime_state.StopKernel(_, unrelated, run)] = state.waiting
  let state =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "late-cleanup",
      unrelated,
      run(),
    )
  runtime_state.stop_failure(state, "late-cleanup")
  |> option.is_some
  |> should.be_true
  let reply = process.new_subject()
  let state =
    kernels.begin_stop(state, "late-cleanup", runtime_state.ResetKernel(reply))
  let assert [runtime_state.StopKernel(_, retry, run)] = state.waiting
  process.send(permit, Nil)
  let assert Ok(Nil) = run()
  let state =
    kernels.stopped(
      runtime_state.State(..state, waiting: []),
      "late-cleanup",
      retry,
      Ok(Nil),
    )
  runtime_state.stop_failure(state, "late-cleanup") |> should.equal(None)
  let assert Ok(Nil) = process.receive(reply, 5000)
  let assert Ok(Nil) = process.receive(attempts, 5000)
  let assert Ok(Nil) = process.receive(attempts, 5000)
  process.receive(attempts, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
}

/// Holding unpublished cleanup credits models blocked retirements without
/// allocating hundreds of external kernels. Reads and later admission must work.
pub fn pending_cleanup_bounds_new_resource_allocation_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let release = ownership_support.new_gate()
  let host = killable_host([context_gate("gated", notes, release)], ["gated"])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let credits =
    list.repeat(Nil, 1000)
    |> list.filter_map(fn(_) {
      let generation = reference.new()
      case
        admission.reserve_generation(host.admission, "retirement", generation)
      {
        True -> Ok(generation)
        False -> Error(Nil)
      }
    })
  { list.length(credits) < 1000 } |> should.be_true
  let reply = process.new_subject()
  prepare_async(host, "cleanup-budget", workspace, reply)
  let assert Ok(Error(_)) = process.receive(reply, 10_000)
  ownership_support.admission_barrier(host)
  process.receive(notes, 0) |> should.equal(Error(Nil))
  list.each(credits, admission.release_generation(host.admission, _))
  prepare_async(host, "cleanup-budget", workspace, reply)
  await_entered(notes, "gated")
  process.send(release, Nil)
  let assert Ok(Ok(_)) = process.receive(reply, 10_000)
  runtime.stop(host)
}

/// Runtime death can overlap slot reservation and producer registration.
/// Every attempt must answer once, whether it was accepted or refused.
pub fn runtime_death_during_a_producer_burst_answers_each_attempt_once_test() -> Nil {
  let workspace = scratch.directory("runtime-workspace-")
  let host = killable_host([], [])
  use <- ownership_support.with_runtime_cleanup(runtime_pid(host), workspace)
  let replies = process.new_subject()
  ownership_support.suspend(runtime_pid(host))
  list.repeat(Nil, 1000)
  |> list.index_map(fn(_, index) {
    case index == 10 {
      True -> process.kill(runtime_pid(host))
      False -> Nil
    }
    runtime.prepare_session_request(host, "owner-race", workspace, process.send(
      replies,
      _,
    ))
  })
  |> list.each(fn(_) {
    let assert Ok(Error(_)) = process.receive(replies, 10_000)
    Nil
  })
  await_down(admission.owner(host.admission))
  process.receive(replies, 0) |> should.equal(Error(Nil))
}
