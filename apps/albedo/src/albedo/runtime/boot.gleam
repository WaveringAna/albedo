//// The runtime's scheduler: admits waiting preparations, boots, attaches,
//// upgrades, and observations into a bounded set of workers, and reattaches
//// recorded kernels after a daemon restart.

import albedo/assembly/composition/composition
import albedo/kernel as python
import albedo/platform/host/host_memory
import albedo/runtime/admission
import albedo/runtime/boot/kernels
import albedo/runtime/boot/measurement
import albedo/runtime/boot/preparation
import albedo/runtime/boot/reload
import albedo/runtime/boot/requests
import albedo/runtime/boot/upgrade
import albedo/runtime/catalog
import albedo/runtime/observation
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo_clock
import albedo_env/log
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Admit the oldest eligible request, preserving order within each class.
/// Kernels belong to the store and outlive the workers that prepare them.
pub fn boot_next(state: runtime_state.State) -> runtime_state.State {
  measurement.sample(state)
  schedule(refill(discard_stale_spares(state)))
}

fn schedule(state: runtime_state.State) -> runtime_state.State {
  let #(preparations, observations, stops) = runtime_state.worker_counts(state)
  let running = preparations + observations
  let #(skipped, eligible) = {
    list.split_while(state.waiting, fn(request) {
      case request {
        runtime_state.StopKernel(..) -> stops >= 2
        runtime_state.WarmSpare(..) -> running >= runtime_state.boot_slots - 1
        // Never behind the session's own preparation, which can wait on a
        // slow remote host. A read that preparation publishes under is
        // superseded and retried, so it still answers what was loaded.
        runtime_state.Observe(..) ->
          running >= runtime_state.boot_slots
          || observations >= runtime_state.boot_slots - 1
        runtime_state.StopSpare(..)
        | runtime_state.Compose(..)
        | runtime_state.BootKernel(..)
        | runtime_state.AttachKernel(..)
        | runtime_state.UpgradeKernel(..)
        | runtime_state.RecomposeDesired(..)
        | runtime_state.SwapStale(..)
        | runtime_state.ApplyReload(..) ->
          running >= runtime_state.boot_slots
          || preparations >= runtime_state.boot_slots - 1
      }
    })
  }
  case eligible {
    [request, ..rest] -> {
      let state =
        runtime_state.State(..state, waiting: list.append(skipped, rest))
      let allowed = case runtime_state.work_generation(request) {
        Some(#(id, generation)) ->
          admission.reserve_generation(state.admission, id, generation)
        None -> True
      }
      case allowed {
        False -> {
          process.send(state.self, refused_budget(request))
          schedule(state)
        }
        True -> {
          let #(state, spare) = reserve_spare(state, request)
          schedule(start(state, request, spare))
        }
      }
    }
    [] -> state
  }
}

fn refused_budget(request: runtime_state.BootRequest) -> runtime_state.Message {
  let reason = "runtime cleanup reservation is full"
  case request {
    runtime_state.Compose(id, _, generation) ->
      runtime_state.Composed(id, generation, Error(reason))
    runtime_state.BootKernel(id, generation, _) ->
      runtime_state.Booted(id, generation, Error(python.Unavailable(reason)))
    runtime_state.SwapStale(id, generation, _, session) ->
      runtime_state.Booted(
        id,
        generation,
        Ok(runtime_state.handed_out(session)),
      )
    runtime_state.AttachKernel(id, generation, cached, reply) ->
      runtime_state.Reattached(
        id,
        generation,
        cached,
        Error(python.Unavailable(reason)),
        reply,
      )
    runtime_state.UpgradeKernel(id, generation, _, previous, answer) ->
      runtime_state.UpgradedKernel(
        id,
        generation,
        previous,
        Error(reason),
        answer,
      )
    runtime_state.RecomposeDesired(id, generation, _, previous, _, reply) ->
      runtime_state.Recomposed(id, generation, previous, Error(reason), reply)
    runtime_state.ApplyReload(id, generation, application) ->
      runtime_state.ReloadFinished(
        id,
        generation,
        application,
        runtime_state.ReloadUncertain(reason),
      )
    runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..)
    | runtime_state.StopKernel(..)
    | runtime_state.Observe(..) -> runtime_state.FillSpares
  }
}

/// Runs `compute` off the actor as admitted work under a fresh ticket. The
/// worker reports `deliver(value)`, then stays until the runtime settles that
/// result; if the runtime ends first, `orphaned` releases the value. When the
/// worker exits without reporting, the runtime handles `abandoned` instead.
fn work(
  state: runtime_state.State,
  request: Option(runtime_state.BootRequest),
  compute: fn() -> a,
  report: Report(a),
) -> runtime_state.State {
  let self = state.self
  let ticket = reference.new()
  measurement.started(ticket, request)
  let class = case request {
    Some(request) -> work_class(request)
    None -> runtime_state.StopWork
  }
  // Cleanup can be scheduled on behalf of a suspended runtime. Its workers
  // must observe the runtime that will settle their results.
  let runtime = process.subject_owner(self) |> result.unwrap(process.self())
  let pid =
    process.spawn_unlinked(fn() {
      let value = compute()
      let settled = process.new_subject()
      let runtime_exit = process.monitor(runtime)
      process.send(
        self,
        runtime_state.Finished(ticket, report.deliver(value), settled),
      )
      let accepted =
        process.new_selector()
        |> process.select_map(settled, fn(_) { True })
        |> process.select_specific_monitor(runtime_exit, fn(_) { False })
        |> process.selector_receive_forever
      case accepted {
        True -> Nil
        False -> report.orphaned(value)
      }
    })
  let monitor = process.monitor(pid)
  runtime_state.State(
    ..state,
    working: dict.insert(
      state.working,
      ticket,
      runtime_state.Work(pid, monitor, report.abandoned, class, request),
    ),
  )
}

/// How one kind of admitted work reports: its result message, how a value
/// nobody settles is released, and what stands in for a missing result.
type Report(a) {
  Report(
    deliver: fn(a) -> runtime_state.Message,
    orphaned: fn(a) -> Nil,
    abandoned: runtime_state.Message,
  )
}

fn ignored(_value: a) -> Nil {
  Nil
}

fn stop_orphaned_spare(outcome: Result(python.Spare, python.Error)) -> Nil {
  case outcome {
    Ok(spare) -> {
      let _stopped = python.stop_spare(spare)
      Nil
    }
    Error(_) -> Nil
  }
}

/// A tracked worker's result arrived: retire its ticket. `Error` means the
/// ticket was already settled, so the result is a duplicate to ignore.
pub fn finish(
  state: runtime_state.State,
  ticket: Reference,
  outcome: runtime_state.Message,
) -> Result(runtime_state.State, Nil) {
  use work <- result.map(dict.get(state.working, ticket))
  measurement.finished(ticket, measurement.Reported(outcome))
  process.demonitor_process(work.monitor)
  runtime_state.State(..state, working: dict.delete(state.working, ticket))
  |> requests.settled(ticket, work.request)
}

/// A monitored process ended. For admitted work that never reported, the
/// message standing in for its result; anything else is not ours to settle.
pub fn exited(
  state: runtime_state.State,
  down: process.Down,
) -> Result(#(runtime_state.State, runtime_state.Message), Nil) {
  let found = case down {
    process.ProcessDown(monitor:, ..) ->
      dict.to_list(state.working)
      |> list.find(fn(entry) { { entry.1 }.monitor == monitor })
    process.PortDown(..) -> Error(Nil)
  }
  use #(ticket, work) <- result.map(found)
  measurement.finished(ticket, measurement.Exited)
  #(
    runtime_state.State(..state, working: dict.delete(state.working, ticket))
      |> requests.settled(ticket, work.request),
    work.abandoned,
  )
}

/// One admitted request's worker. Each captures what it needs from the
/// state here; none holds the state itself.
fn start(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  spare: Option(python.Spare),
) -> runtime_state.State {
  mark_worker_running(state, request)
  let runtime_owner = process.self()
  let owner = state.ledger
  let inventory =
    observation.composition_inventory(state.ledger, state.installed)
  let lost = fn(kind) {
    runtime_state.Abandoned(request, kind <> " worker exited before reporting")
  }
  case request {
    runtime_state.WarmSpare(ticket) ->
      start_spare_worker(state, request, ticket, runtime_owner)
    runtime_state.StopSpare(ticket, spare) ->
      work(
        state,
        Some(request),
        fn() { python.stop_spare(spare) },
        Report(
          runtime_state.SpareStopped(ticket, spare, _),
          ignored,
          runtime_state.SpareStopped(
            ticket,
            spare,
            Error("spare stop worker exited before reporting"),
          ),
        ),
      )
    runtime_state.StopKernel(id, generation, run) ->
      work(
        state,
        Some(request),
        fn() { albedo_protect.guarded(run) },
        Report(
          runtime_state.Stopped(id, generation, _),
          ignored,
          runtime_state.Stopped(
            id,
            generation,
            Error("kernel stop worker exited before confirming completion"),
          ),
        ),
      )
    runtime_state.Observe(id, home, reply, retries, _) ->
      start_observation_worker(
        state,
        request,
        id,
        home,
        reply,
        retries,
        inventory,
      )
    runtime_state.Compose(id, cwd, generation) ->
      start_composition_worker(
        state,
        request,
        id,
        cwd,
        generation,
        runtime_owner,
        inventory,
      )
    runtime_state.BootKernel(id, generation, cached) ->
      work(
        state,
        Some(request),
        fn() { state.open_kernel(owner, id, cached, spare) },
        Report(
          runtime_state.Booted(id, generation, _),
          drop_if_booted("boot for a stopped runtime"),
          runtime_state.BootAbandoned(
            id,
            generation,
            spare,
            "kernel boot worker exited before reporting",
          ),
        ),
      )
    runtime_state.SwapStale(id, generation, cached, session) ->
      work(
        state,
        Some(request),
        fn() { upgrade.swap_stale(owner, id, cached, session) },
        Report(
          runtime_state.Booted(id, generation, _),
          drop_if_booted("upgrade for a stopped runtime"),
          lost("stale kernel swap"),
        ),
      )
    runtime_state.AttachKernel(id, generation, cached, reply) ->
      start_reattach_worker(
        state,
        request,
        id,
        generation,
        cached,
        reply,
        owner,
        lost,
      )
    runtime_state.UpgradeKernel(id, generation, cached, previous, answer) ->
      start_upgrade_worker(
        state,
        request,
        id,
        generation,
        cached,
        previous,
        answer,
        owner,
        lost,
      )
    runtime_state.RecomposeDesired(
      id,
      generation,
      cwd,
      previous,
      active_strategy,
      reply,
    ) ->
      start_recomposition_worker(
        state,
        request,
        id,
        generation,
        cwd,
        previous,
        active_strategy,
        reply,
        runtime_owner,
        inventory,
      )
    runtime_state.ApplyReload(id, generation, application) ->
      work(
        state,
        Some(request),
        fn() { reload.apply(inventory, id, application) },
        Report(
          runtime_state.ReloadFinished(id, generation, application, _),
          reload.orphaned_application(application, _),
          lost("reload application"),
        ),
      )
  }
}

fn mark_worker_running(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
) -> Nil {
  case request {
    runtime_state.Observe(ticket: Some(ticket), ..) ->
      admission.running_ticket(ticket)
    runtime_state.Compose(id: id, generation: generation, ..)
    | runtime_state.BootKernel(id, generation, ..)
    | runtime_state.AttachKernel(id, generation, ..)
    | runtime_state.UpgradeKernel(id, generation, ..)
    | runtime_state.RecomposeDesired(id, generation, ..)
    | runtime_state.SwapStale(id, generation, ..)
    | runtime_state.ApplyReload(id, generation, ..) ->
      admission.running(state.admission, id, generation)
    runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..)
    | runtime_state.StopKernel(..)
    | runtime_state.Observe(ticket: None, ..) -> Nil
  }
}

fn start_spare_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  ticket: Reference,
  runtime_owner: process.Pid,
) -> runtime_state.State {
  let preload = shared.read(state.installed).preload
  work(
    state,
    Some(request),
    fn() {
      albedo_protect.attempt(fn() { state.start_spare(runtime_owner, preload) })
      |> result.replace_error(python.Unavailable("spare worker exited"))
      |> result.flatten
    },
    Report(
      runtime_state.SpareReady(ticket, _),
      stop_orphaned_spare,
      runtime_state.SpareAbandoned(ticket),
    ),
  )
}

fn start_observation_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  id: String,
  home: String,
  reply: runtime_state.ObservationReply,
  retries: Int,
  inventory: catalog.Inventory,
) -> runtime_state.State {
  let retained = observation.bases_for(state, id)
  let cached = dict.get(state.compositions, id) |> option.from_result
  let reason =
    catalog.Failed("composition observation worker exited before reporting")
  work(
    state,
    Some(request),
    fn() { observation.observe(inventory, retained, cached, home, id, reply) },
    Report(
      fn(
        read: #(
          Result(runtime_state.Desired, catalog.Failure),
          runtime_state.ObservationResult,
        ),
      ) {
        runtime_state.Observed(id, home, retries, cached, read.0, reply, read.1)
      },
      ignored,
      runtime_state.Observed(
        id,
        home,
        retries,
        cached,
        Error(reason),
        reply,
        case reply {
          runtime_state.CompositionReply(_) ->
            runtime_state.CompositionResult(Error(reason))
          runtime_state.CatalogReply(_) ->
            runtime_state.CatalogResult(Error(reason))
        },
      ),
    ),
  )
}

fn start_composition_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  id: String,
  cwd: String,
  generation: Reference,
  runtime_owner: process.Pid,
  inventory: catalog.Inventory,
) -> runtime_state.State {
  let retained = observation.retained_basis(state)
  work(
    state,
    Some(request),
    fn() {
      let preparation = extension.preparation_owner(runtime_owner)
      preparation.build_cached(
        inventory,
        preparation,
        id,
        cwd,
        None,
        [],
        retained,
      )
    },
    Report(
      runtime_state.Composed(id, generation, _),
      fn(prepared) {
        case prepared {
          Ok(cached) -> composition.close(cached.composition)
          Error(_) -> Nil
        }
      },
      runtime_state.PreparationAbandoned(request),
    ),
  )
}

fn start_reattach_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  id: String,
  generation: Reference,
  cached: runtime_state.Cached,
  reply: Subject(Nil),
  owner: store.Store,
  lost: fn(String) -> runtime_state.Message,
) -> runtime_state.State {
  work(
    state,
    Some(request),
    fn() { Ok(kernels.resume_kernel(owner, id, cached)) },
    Report(
      runtime_state.Reattached(id, generation, cached, _, reply),
      fn(outcome) {
        case outcome {
          Ok(Some(session)) ->
            kernels.drop_kernel(
              "reattach for a stopped runtime",
              session.kernel,
            )
          _ -> Nil
        }
        process.send(reply, Nil)
      },
      lost("kernel reattach"),
    ),
  )
}

fn start_upgrade_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  id: String,
  generation: Reference,
  cached: runtime_state.Cached,
  previous: Option(runtime_state.Session),
  answer: fn(Result(runtime_state.KernelUpgrade, String)) -> Nil,
  owner: store.Store,
  lost: fn(String) -> runtime_state.Message,
) -> runtime_state.State {
  work(
    state,
    Some(request),
    fn() { upgrade.upgrade_value(owner, id, cached, previous) },
    Report(
      runtime_state.UpgradedKernel(id, generation, previous, _, answer),
      fn(outcome) {
        case upgrade.discard_upgrade(previous, outcome) {
          Ok(_) -> Nil
          Error(reason) -> log.warning("orphaned upgrade cleanup: " <> reason)
        }
        answer(Error("runtime owner stopped during kernel upgrade"))
      },
      lost("kernel upgrade"),
    ),
  )
}

fn start_recomposition_worker(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  id: String,
  generation: Reference,
  cwd: String,
  previous: Option(runtime_state.Session),
  active_strategy: Option(String),
  reply: Subject(runtime_state.Application),
  runtime_owner: process.Pid,
  inventory: catalog.Inventory,
) -> runtime_state.State {
  let retained = observation.retained_basis(state)
  work(
    state,
    Some(request),
    fn() {
      let preparation = extension.preparation_owner(runtime_owner)
      reload.recompose_desired(
        inventory,
        preparation,
        retained,
        id,
        cwd,
        active_strategy,
      )
      |> result.map_error(fn(reason) {
        "could not reload extensions: " <> reason
      })
    },
    Report(
      runtime_state.Recomposed(id, generation, previous, _, reply),
      reload.orphaned_candidate(previous, _, reply),
      runtime_state.PreparationAbandoned(request),
    ),
  )
}

fn work_class(request: runtime_state.BootRequest) -> runtime_state.WorkClass {
  case request {
    runtime_state.StopKernel(..) -> runtime_state.StopWork
    runtime_state.Observe(..) -> runtime_state.ObservationWork
    runtime_state.Compose(..)
    | runtime_state.BootKernel(..)
    | runtime_state.AttachKernel(..)
    | runtime_state.UpgradeKernel(..)
    | runtime_state.RecomposeDesired(..)
    | runtime_state.SwapStale(..)
    | runtime_state.ApplyReload(..)
    | runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..) -> runtime_state.PreparationWork
  }
}

/// Kernel work ended without a result, so its effect on the kernel is
/// unknown. Everyone waiting hears so, the still-valid composition stays,
/// and the kernel is stopped to reconcile rather than retried or restored.
pub fn abandoned(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
  reason: String,
) -> runtime_state.State {
  case request {
    runtime_state.BootKernel(id, generation, _) ->
      kernel_lost(state, id, generation, None, reason)
    runtime_state.SwapStale(id, generation, _, session) ->
      kernel_lost(state, id, generation, Some(session), reason)
    runtime_state.AttachKernel(id, generation, _, reply) -> {
      let state = kernel_lost(state, id, generation, None, reason)
      process.send(reply, Nil)
      state
    }
    runtime_state.UpgradeKernel(id, generation, _, previous, answer) -> {
      answer(Error(reason))
      kernel_lost(state, id, generation, previous, reason)
    }
    runtime_state.ApplyReload(id, generation, application) ->
      reload.settle(
        state,
        id,
        generation,
        application,
        runtime_state.ReloadUncertain(reason),
      )
    runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..)
    | runtime_state.StopKernel(..)
    | runtime_state.Observe(..)
    | runtime_state.Compose(..)
    | runtime_state.RecomposeDesired(..) -> state
  }
}

pub fn preparation_abandoned(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
) -> runtime_state.State {
  case runtime_state.work_generation(request) {
    Some(#(_, generation)) ->
      admission.unknown_generation(state.admission, generation)
    None -> Nil
  }
  case request {
    runtime_state.Compose(id, _, generation) ->
      preparation.composed(
        state,
        id,
        generation,
        Error("preparation worker exited; resource cleanup is unconfirmed"),
      )
    runtime_state.RecomposeDesired(id, generation, _, previous, _, reply) ->
      reload.recomposed(
        state,
        id,
        generation,
        previous,
        Error("reload preparation exited; resource cleanup is unconfirmed"),
        reply,
      )
    runtime_state.WarmSpare(..)
    | runtime_state.StopSpare(..)
    | runtime_state.StopKernel(..)
    | runtime_state.Observe(..)
    | runtime_state.BootKernel(..)
    | runtime_state.AttachKernel(..)
    | runtime_state.UpgradeKernel(..)
    | runtime_state.SwapStale(..)
    | runtime_state.ApplyReload(..) -> state
  }
}

/// A reserved spare remains owned even when its consumer is force-killed.
pub fn boot_abandoned(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  spare: Option(python.Spare),
  reason: String,
) -> runtime_state.State {
  let state = case spare {
    Some(spare) -> retire_spares(state, state.spares, [spare])
    None -> state
  }
  kernel_lost(state, id, generation, None, reason)
}

fn kernel_lost(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  known: Option(runtime_state.Session),
  reason: String,
) -> runtime_state.State {
  case runtime_state.current_waiters(state, id, generation) {
    Error(_) ->
      kernels.reconcile_generation(state, id, generation, known, fn() { Nil })
    Ok(_) -> {
      let state =
        runtime_state.finish_commands(
          state,
          id,
          dict.get(state.compositions, id) |> result.replace_error(reason),
        )
        |> runtime_state.generation_lost(id, reason)
      kernels.reconcile_generation(state, id, generation, known, fn() { Nil })
      |> runtime_state.replay(id)
    }
  }
}

/// A kernel that booted for a runtime that stopped has no one to hold it.
fn drop_if_booted(
  context: String,
) -> fn(Result(runtime_state.Session, python.Error)) -> Nil {
  fn(outcome: Result(runtime_state.Session, python.Error)) {
    case outcome {
      Ok(session) -> kernels.drop_kernel(context, session.kernel)
      Error(_) -> Nil
    }
  }
}

/// Start attaching to a session's recorded kernel, unless the session already
/// has its kernel or is getting one. It takes a boot slot while it runs.
pub fn reattach(
  state: runtime_state.State,
  id: String,
  cwd: String,
  reply: Subject(Nil),
) -> runtime_state.State {
  case dict.has_key(state.preparing, id) {
    True ->
      runtime_state.defer(state, id, runtime_state.Reattach(id, cwd, reply))
    False -> reattach_prepared(state, id, cwd, reply)
  }
}

fn reattach_prepared(
  state: runtime_state.State,
  id: String,
  cwd: String,
  reply: Subject(Nil),
) -> runtime_state.State {
  // A bridge owner can die while its detached Python process survives.
  // Remove that stale handle so recorded recovery can adopt the process again.
  let state = case dict.get(state.sessions, id) {
    Ok(session) ->
      case python.alive(session.kernel) {
        True -> state
        False -> runtime_state.without_session(state, id)
      }
    Error(_) -> state
  }
  let busy =
    dict.has_key(state.sessions, id)
    || dict.has_key(state.booting, id)
    || state.detaching
  case busy {
    True -> {
      process.send(reply, Nil)
      state
    }
    False -> {
      let generation = reference.new()
      let state = runtime_state.admit(state, id, generation, [])
      case dict.get(state.compositions, id) {
        Ok(cached) if cached.cwd == cwd ->
          runtime_state.enqueue(
            state,
            runtime_state.AttachKernel(id, generation, cached, reply),
          )
        _ ->
          preparation.prepare(
            state,
            id,
            cwd,
            generation,
            runtime_state.AttachRecorded(reply),
          )
      }
    }
  }
}

/// An attach finished. Whoever asked for the kernel meanwhile gets it; when
/// there was nothing to attach to, they get a fresh boot instead.
pub fn reattached(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  cached: runtime_state.Cached,
  outcome: Result(Option(runtime_state.Session), python.Error),
  reply: Subject(Nil),
) -> runtime_state.State {
  let state = case runtime_state.current_waiters(state, id, generation) {
    Ok(waiters) ->
      runtime_state.finish_commands(state, id, Ok(cached))
      |> preparation.settled(
        id,
        generation,
        cached,
        option.from_result(outcome) |> option.flatten,
        waiters,
      )
    _ ->
      case outcome {
        Ok(Some(session)) ->
          kernels.retire(state, id, fn() { python.stop(session.kernel) })
        _ -> state
      }
  }
  // Answered once the attach is in the state, so a caller's next read sees it.
  process.send(reply, Nil)
  state
}

/// Drain resources only after all admitted work, including stops, has settled.
/// The storage close must be confirmed by the monotonic `deadline`; one still
/// queued then is reported as the shutdown's failure, not taken as done.
pub fn shutdown(
  state: runtime_state.State,
  reply: Subject(runtime_state.StopAnswer),
  deadline: runtime_state.StopDeadline,
) -> runtime_state.State {
  let sessions = dict.values(state.sessions)
  let compositions = dict.values(state.compositions)
  let detach = state.detaching
  let spares = list.append(state.spares, state.retired_spares)
  let ledger = state.ledger
  work(
    state,
    None,
    fn() {
      teardown_then_close(ledger, deadline, fn() {
        list.each(spares, fn(spare) {
          case python.stop_spare(spare) {
            Error(reason) -> log.warning("spare shutdown: " <> reason)
            Ok(_) -> Nil
          }
        })
        list.each(sessions, fn(session) {
          case detach {
            True -> python.detach(session.kernel)
            False -> kernels.drop_kernel("runtime stop", session.kernel)
          }
        })
        list.each(compositions, fn(cached) {
          composition.close(cached.composition)
        })
      })
    },
    Report(
      runtime_state.ShutdownComplete(reply, _),
      ignored,
      runtime_state.ShutdownComplete(
        reply,
        Error("runtime shutdown worker exited before confirming cleanup"),
      ),
    ),
  )
}

/// Runs `teardown` (kernels and extensions) in a process of its own, then
/// closes `ledger`, answering by `deadline`. A detach or close that blocks
/// cannot keep the answer past the deadline, and storage is not closed under
/// teardown that may still be writing to it. The teardown process closes the
/// store itself once teardown finishes, so a teardown that ends after the
/// deadline, when nobody waits for it any more, still leaves the store closed
/// rather than its writer, readers, and checkpointer running.
@internal
pub fn teardown_then_close(
  ledger: store.Store,
  deadline: runtime_state.StopDeadline,
  teardown: fn() -> Nil,
) -> Result(Nil, String) {
  use _ <- result.try(
    before_deadline(deadline, teardown, then: fn() {
      // A close `close_storage` already queued makes this one find the
      // store closed.
      let _closed = store.close(ledger)
      Nil
    }),
  )
  close_storage(ledger, deadline)
}

/// Closes `ledger` by `deadline`, in waits of at most 100 ms so a deadline a
/// later stop tightened applies. A close that timed out stays queued, and
/// queueing another is harmless: the first to reach the writer closes the
/// store, and the rest find it closed.
fn close_storage(
  ledger: store.Store,
  deadline: runtime_state.StopDeadline,
) -> Result(Nil, String) {
  let left =
    runtime_state.stop_deadline_at(deadline) - albedo_clock.monotonic_ms()
  case store.close_within(ledger, int.max(0, int.min(left, 100))) {
    Ok(Nil) -> Ok(Nil)
    Error(store.CloseFailed) ->
      Error("storage stopped without closing its connections")
    Error(store.CloseTimedOut) if left <= 100 ->
      Error("storage did not finish closing before the runtime stop deadline")
    Error(store.CloseTimedOut) -> close_storage(ledger, deadline)
  }
}

/// Runs `phase` in a process of its own and waits for it until `deadline`,
/// rereading the deadline at least every 100 ms in case a later stop
/// tightened it. The phase keeps running past the deadline; the error says
/// it did not finish. The same process runs `afterwards` once the phase is
/// done, whether or not anyone still waits for it.
fn before_deadline(
  deadline: runtime_state.StopDeadline,
  phase: fn() -> Nil,
  then afterwards: fn() -> Nil,
) -> Result(Nil, String) {
  let done = process.new_subject()
  let phase =
    process.spawn_unlinked(fn() {
      phase()
      process.send(done, Nil)
      afterwards()
    })
  let watched = process.monitor(phase)
  let selector =
    process.new_selector()
    |> process.select_map(done, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(watched, fn(_) {
      Error("kernel and extension shutdown crashed")
    })
  await_phase(selector, deadline)
}

fn await_phase(
  selector: process.Selector(Result(Nil, String)),
  deadline: runtime_state.StopDeadline,
) -> Result(Nil, String) {
  let left =
    runtime_state.stop_deadline_at(deadline) - albedo_clock.monotonic_ms()
  case left <= 0 {
    True ->
      Error(
        "kernels and extensions did not finish stopping before the runtime stop deadline",
      )
    False ->
      case process.selector_receive(selector, int.min(left, 100)) {
        Ok(outcome) -> outcome
        Error(Nil) -> await_phase(selector, deadline)
      }
  }
}

/// Reserve a ready spare before the worker starts. A ticket is never returned.
fn reserve_spare(
  state: runtime_state.State,
  request: runtime_state.BootRequest,
) -> #(runtime_state.State, Option(python.Spare)) {
  case request, state.spares {
    runtime_state.BootKernel(..), [spare, ..rest] -> #(
      runtime_state.State(..state, spares: rest),
      Some(spare),
    )
    _, _ -> #(state, None)
  }
}

/// Refill behind ordinary work and retain a finite ticket for every warmup.
fn refill(state: runtime_state.State) -> runtime_state.State {
  let #(background, foreground) =
    list.partition(state.waiting, fn(request) {
      case request {
        runtime_state.WarmSpare(_) -> True
        _ -> False
      }
    })
  let state =
    runtime_state.State(..state, waiting: list.append(foreground, background))
  let missing =
    wanted_spares(state)
    - list.length(state.spares)
    - dict.size(state.warming)
    - list.length(state.retired_spares)
    - state.unconfirmed_spares
  case
    missing > 0
    && state.shutdown == None
    && !state.detaching
    && !state.spare_retry
    && state.unconfirmed_spares == 0
  {
    False -> state
    True -> {
      let ticket = reference.new()
      runtime_state.State(
        ..state,
        warming: dict.insert(state.warming, ticket, False),
      )
      |> runtime_state.enqueue(runtime_state.WarmSpare(ticket))
      |> refill
    }
  }
}

pub fn spare_ready(
  state: runtime_state.State,
  ticket: Reference,
  outcome: Result(python.Spare, python.Error),
) -> runtime_state.State {
  let valid = dict.get(state.warming, ticket) == Ok(False)
  let state =
    runtime_state.State(..state, warming: dict.delete(state.warming, ticket))
  case outcome {
    Ok(spare) if valid ->
      runtime_state.State(..state, spares: [spare, ..state.spares])
    Ok(spare) -> retire_spares(state, state.spares, [spare])
    Error(_) -> {
      let _timer =
        albedo_clock.send_after(state.self, 1000, runtime_state.FillSpares)
      runtime_state.State(..state, spare_retry: True)
    }
  }
}

/// The pause after a failed warmup is over: warm spares again.
pub fn fill_spares(state: runtime_state.State) -> runtime_state.State {
  boot_next(runtime_state.State(..state, spare_retry: False))
}

/// A spare's stop finished. One that failed keeps its place in the pool.
pub fn spare_stopped(
  state: runtime_state.State,
  ticket: Reference,
  spare: python.Spare,
  outcome: Result(Nil, String),
) -> runtime_state.State {
  let state =
    runtime_state.State(..state, warming: dict.delete(state.warming, ticket))
  case outcome {
    Error(reason) -> {
      log.warning("spare stop: " <> reason)
      runtime_state.State(..state, retired_spares: [
        spare,
        ..state.retired_spares
      ])
    }
    Ok(_) -> state
  }
}

/// The worker may already have allocated a custodian. Release admission,
/// retain its pool budget, and fence new warmups until the runtime ends.
pub fn spare_abandoned(
  state: runtime_state.State,
  ticket: Reference,
) -> runtime_state.State {
  use <- bool.guard(when: !dict.has_key(state.warming, ticket), return: state)
  log.warning(
    "spare warmup outcome is unknown; further warmups disabled until runtime restart",
  )
  runtime_state.State(
    ..state,
    warming: dict.delete(state.warming, ticket),
    unconfirmed_spares: state.unconfirmed_spares + 1,
  )
}

pub fn invalidate_spares(state: runtime_state.State) -> runtime_state.State {
  let state =
    runtime_state.State(
      ..state,
      warming: dict.map_values(state.warming, fn(_, _) { True }),
    )
  retire_spares(state, [], state.spares)
}

fn discard_stale_spares(state: runtime_state.State) -> runtime_state.State {
  let #(current, stale) = list.partition(state.spares, python.spare_current)
  retire_spares(state, current, stale)
}

fn retire_spares(
  state: runtime_state.State,
  current: List(python.Spare),
  stale: List(python.Spare),
) -> runtime_state.State {
  list.fold(
    stale,
    runtime_state.State(..state, spares: current),
    fn(state, spare) {
      let ticket = reference.new()
      runtime_state.State(
        ..state,
        warming: dict.insert(state.warming, ticket, True),
      )
      |> runtime_state.enqueue(runtime_state.StopSpare(ticket, spare))
    },
  )
}

/// Kernels should be released now: live ones are near the memory budget (as
/// the last sweep measured, or as this many kernels at its average come to)
/// and the runtime is not shutting down or detaching. Release does not wait
/// for a ready spare, so a drained pool costs the next open a cold boot.
pub fn pressed(state: runtime_state.State) -> Bool {
  host_memory.live_kernel_pressure(dict.size(state.sessions))
  && state.shutdown == None
  && !state.detaching
}

/// How long spares stay warm after the last wake.
const spare_quiet_ms = 60_000

/// Spares are kept only while released sessions wake, since their opens are
/// what adopt one; at rest there are none.
fn wanted_spares(state: runtime_state.State) -> Int {
  use <- bool.guard(
    when: state.now() < state.spare_demand,
    return: state.spare_target,
  )
  0
}

/// A released session woke: keep spares warm until `spare_quiet_ms` passes
/// without another.
pub fn want_spares(state: runtime_state.State) -> runtime_state.State {
  case state.spare_timer {
    Some(timer) -> {
      let _cancelled = process.cancel_timer(timer)
      Nil
    }
    None -> Nil
  }
  let timer =
    albedo_clock.send_after(
      state.self,
      spare_quiet_ms,
      runtime_state.SparesQuiet,
    )
  runtime_state.State(
    ..state,
    spare_timer: Some(timer),
    spare_demand: state.now() + albedo_clock.delay_ms(spare_quiet_ms),
  )
}

/// Past the demand, ready spares exit.
pub fn spares_quiet(state: runtime_state.State) -> runtime_state.State {
  case wanted_spares(state) {
    0 ->
      retire_spares(
        runtime_state.State(..state, spare_timer: None),
        [],
        state.spares,
      )
    _ -> state
  }
}
