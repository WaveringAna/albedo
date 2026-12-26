//// Apply saved extension choices beside the loaded composition. Kernel
//// shutdown is irreversible; every outcome reports the surviving handle.

import albedo/composition/composition
import albedo/composition/selection
import albedo/kernel as python
import albedo/runtime/admission
import albedo/runtime/catalog as session_catalog
import albedo/runtime/kernels
import albedo/runtime/observation
import albedo/runtime/preparation
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo_protect
import albedo_sdk/extension
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// A reload candidate whose runtime stopped before settling it: release it
/// and the session's kernel, and tell the caller.
pub fn orphaned_candidate(
  previous: Option(runtime_state.Session),
  outcome: Result(runtime_state.Cached, String),
  reply: Subject(runtime_state.Application),
) -> Nil {
  case outcome {
    Ok(candidate) -> composition.close(candidate.composition)
    Error(_) -> Nil
  }
  drop_session(previous)
  process.send(reply, stopped_runtime())
}

/// A reload application whose runtime stopped before settling it.
pub fn orphaned_application(
  application: runtime_state.ReloadApplication,
  outcome: runtime_state.ReloadOutcome,
) -> Nil {
  drop_session(application_kernel(application, outcome))
  composition.close(application.candidate.composition)
  process.send(application.reply, stopped_runtime())
}

/// For retirement only: an absent replacement can still leave the previous
/// handle to stop. Selecting a handle does not establish that it is live.
fn application_kernel(
  application: runtime_state.ReloadApplication,
  outcome: runtime_state.ReloadOutcome,
) -> Option(runtime_state.Session) {
  case outcome {
    runtime_state.RoutesRebound(session)
    | runtime_state.KernelReplaced(session) -> Some(session)
    runtime_state.KernelAbsent
    | runtime_state.ReloadRejected(_)
    | runtime_state.ReloadUncertain(_) -> application.previous
  }
}

fn stopped_runtime() -> runtime_state.Application {
  runtime_state.ApplyFailed(None, "runtime owner stopped during reload")
}

fn drop_session(session: Option(runtime_state.Session)) -> Nil {
  case session {
    Some(session) ->
      kernels.drop_kernel("reload for a stopped runtime", session.kernel)
    None -> Nil
  }
}

/// Why the daemon will not run this extension at all, if it quarantined it.
fn quarantine(state: runtime_state.State, name: String) -> Option(String) {
  list.find(shared.read(state.installed).quarantined, fn(failure) {
    failure.name == name
  })
  |> option.from_result
  |> option.map(fn(failure) {
    "extension " <> name <> " is quarantined: " <> failure.reason
  })
}

/// Save the desired choice, then apply it through the same path as reload.
/// A failed application leaves the preference available for a later retry.
pub fn reload(
  state: runtime_state.State,
  id: String,
  cwd: String,
  change: selection.Change,
  reply: Subject(runtime_state.Application),
) -> runtime_state.State {
  let installed = shared.read(state.installed)
  let recorded = {
    use _ <- result.try(case quarantine(state, selection.change_name(change)) {
      Some(error) -> Error(error)
      None -> Ok(Nil)
    })
    use selected <- result.try(selection.propose(
      state.ledger,
      installed.extensions,
      installed.default_enabled,
      id,
      change,
    ))
    use previous <- result.try(selection.enabled(
      state.ledger,
      installed.extensions,
      installed.default_enabled,
      id,
    ))
    selection.record_selected(
      state.ledger,
      id,
      change,
      previous,
      selected,
      installed.extensions,
      installed.default_enabled,
    )
  }
  case recorded {
    Error(reason) -> {
      process.send(
        reply,
        runtime_state.ApplyFailed(
          surviving(dict.get(state.sessions, id) |> option.from_result),
          reason,
        ),
      )
      state
    }
    Ok(_) -> start_desired_reload(state, id, cwd, reply)
  }
}

/// Never restore a handle after its kernel has stopped during replacement.
fn surviving(
  previous: Option(runtime_state.Session),
) -> Option(runtime_state.Session) {
  option.then(previous, fn(session) {
    case python.alive(session.kernel), python.stopped(session.kernel) {
      True, False -> Some(session)
      _, _ -> None
    }
  })
}

pub fn start_desired_reload(
  state: runtime_state.State,
  id: String,
  cwd: String,
  reply: Subject(runtime_state.Application),
) -> runtime_state.State {
  let generation = reference.new()
  let previous = dict.get(state.sessions, id) |> option.from_result
  let active_strategy =
    dict.get(state.compositions, id)
    |> option.from_result
    |> option.then(fn(cached) {
      extension.compaction(composition.extensions(cached.composition))
    })
    |> option.map(fn(strategy) { strategy.name })
  let state =
    runtime_state.without_session(state, id)
    |> runtime_state.admit(id, generation, [])
  runtime_state.State(
    ..state,
    waiting: list.append(state.waiting, [
      runtime_state.RecomposeDesired(
        id,
        generation,
        cwd,
        previous,
        active_strategy,
        reply,
      ),
    ]),
  )
}

/// Builds the candidate composition the saved selection asks for, without
/// touching the live kernel; run by a scheduler worker that `owner` names.
pub fn recompose_desired(
  inventory: session_catalog.Inventory,
  owner: extension.PreparationOwner,
  retained: List(runtime_state.Desired),
  id: String,
  cwd: String,
  active_strategy: Option(String),
) -> Result(runtime_state.Cached, String) {
  use selected <- result.try(selection.enabled(
    inventory.ledger,
    inventory.installed,
    inventory.defaults,
    id,
  ))
  use _ <- result.try(case active_strategy, extension.compaction(selected) {
    Some(name), None ->
      Error("select another compaction strategy to replace " <> name)
    _, _ -> Ok(Nil)
  })
  preparation.build_cached(
    inventory,
    owner,
    id,
    cwd,
    Some(selected),
    list.map(selected, fn(item) { item.name }),
    retained,
  )
}

/// Applies an adopted candidate to the live kernel; run by a scheduler
/// worker, which borrows both compositions and closes neither.
pub fn apply(
  inventory: session_catalog.Inventory,
  id: String,
  application: runtime_state.ReloadApplication,
) -> runtime_state.ReloadOutcome {
  let outcome =
    albedo_protect.attempt(fn() {
      rebound(inventory, id, application.previous, application.candidate)
    })
    |> result.map_error(fn(crash) { python.Unavailable(crash) })
    |> result.flatten
  case outcome {
    Ok(outcome) -> outcome
    Error(error) -> runtime_state.ReloadRejected(error)
  }
}

/// The live kernel over the fresh composition: rebound when its modules are
/// unchanged, swapped when they changed and it can go, and `KernelAbsent`
/// when there is no live kernel, so the next open boots one.
fn rebound(
  inventory: session_catalog.Inventory,
  id: String,
  previous: Option(runtime_state.Session),
  fresh: runtime_state.Cached,
) -> Result(runtime_state.ReloadOutcome, python.Error) {
  case previous {
    None -> Ok(runtime_state.KernelAbsent)
    Some(session) -> {
      use <- bool.guard(
        when: !python.alive(session.kernel),
        return: Ok(runtime_state.KernelAbsent),
      )
      case
        session.cwd == fresh.cwd
        && composition.python_modules(session.composition)
        == composition.python_modules(fresh.composition)
      {
        True -> rebind_routes(inventory, id, session, fresh)
        False -> replace_kernel(inventory, id, session, fresh)
      }
    }
  }
}

fn rebind_routes(
  inventory: session_catalog.Inventory,
  id: String,
  session: runtime_state.Session,
  fresh: runtime_state.Cached,
) -> Result(runtime_state.ReloadOutcome, python.Error) {
  // The reader acknowledges unrestricted reporting before new
  // routes become visible, including to already-running jobs.
  let previous = composition.inner_hook_calls(session.composition)
  let next = composition.inner_hook_calls(fresh.composition)
  use _ <- result.try(case previous, previous == next {
    Some(_), False -> python.configure_hooks(session.kernel, None)
    _, _ -> Ok(Nil)
  })
  python.rebind(
    session.kernel,
    kernels.kernel_routes(inventory.ledger, id, fresh),
  )
  |> result.map(fn(_) {
    case next, previous == next {
      Some(_), False -> {
        let _configured = python.configure_hooks(session.kernel, next)
        Nil
      }
      _, _ -> Nil
    }
    runtime_state.RoutesRebound(kernels.session_over(
      inventory.ledger,
      id,
      fresh,
      session.kernel,
      runtime_state.Kept,
    ))
  })
}

fn replace_kernel(
  inventory: session_catalog.Inventory,
  id: String,
  session: runtime_state.Session,
  fresh: runtime_state.Cached,
) -> Result(runtime_state.ReloadOutcome, python.Error) {
  python.mark_stale(session.kernel, python.Modules)
  use <- bool.guard(
    when: !runtime_state.upgradable(session),
    return: Error(python.Busy),
  )
  kernels.upgrade(inventory.ledger, id, fresh, session.kernel)
  |> result.map_error(fn(failure) { failure.reason })
  |> result.map(fn(upgraded) { runtime_state.KernelReplaced(upgraded.0) })
}

/// The reload's candidate is ready: adopt it and queue its application to
/// the kernel, or fail the reload keeping what was loaded.
pub fn recomposed(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  previous: Option(runtime_state.Session),
  outcome: Result(runtime_state.Cached, String),
  reply: Subject(runtime_state.Application),
) -> runtime_state.State {
  case runtime_state.current_waiters(state, id, generation) {
    Error(_) ->
      closed_during_reload(state, id, generation, reply, fn() {
        let stopped = drop_forgotten(previous)
        case outcome {
          Ok(candidate) -> composition.close(candidate.composition)
          Error(_) -> Nil
        }
        stopped
      })
    Ok(waiters) ->
      case result.try(outcome, preparation.adopted) {
        Error(reason) -> failed(state, id, previous, waiters, reason, reply)
        Ok(candidate) ->
          runtime_state.State(
            ..state,
            waiting: list.append(state.waiting, [
              runtime_state.ApplyReload(
                id,
                generation,
                runtime_state.ReloadApplication(candidate, previous, reply),
              ),
            ]),
          )
      }
  }
}

/// The runtime alone settles an adopted reload: validate the generation before
/// publishing, retaining a checked survivor, or reconciling unknown effects.
/// Worker results and worker death use this same ownership decision.
pub fn settle(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  application: runtime_state.ReloadApplication,
  outcome: runtime_state.ReloadOutcome,
) -> runtime_state.State {
  case runtime_state.current_waiters(state, id, generation) {
    Error(_) ->
      closed_during_reload(state, id, generation, application.reply, fn() {
        let stopped = drop_forgotten(application_kernel(application, outcome))
        composition.close(application.candidate.composition)
        stopped
      })
    Ok(waiters) ->
      case outcome {
        runtime_state.ReloadRejected(error) -> {
          composition.close(application.candidate.composition)
          failed(
            state,
            id,
            application.previous,
            waiters,
            "could not reload extensions: " <> python.describe_error(error),
            application.reply,
          )
        }
        runtime_state.RoutesRebound(session)
        | runtime_state.KernelReplaced(session) ->
          published(
            state,
            id,
            generation,
            application.candidate,
            Some(session),
            waiters,
            application.reply,
          )
        runtime_state.KernelAbsent ->
          published(
            state,
            id,
            generation,
            application.candidate,
            None,
            waiters,
            application.reply,
          )
        runtime_state.ReloadUncertain(reason) ->
          reconcile_application(
            state,
            id,
            generation,
            application,
            waiters,
            reason,
          )
      }
  }
}

/// The application worker exited without reporting, so the kernel may hold
/// the candidate's routes, a staged replacement, or neither. The adopted
/// candidate becomes the loaded composition and the kernel is stopped to
/// reconcile, never restored from `previous`; an unconfirmed stop fences
/// the session like any other.
fn reconcile_application(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  application: runtime_state.ReloadApplication,
  waiters: List(
    runtime_state.Waiter(Result(runtime_state.Session, python.Error)),
  ),
  reason: String,
) -> runtime_state.State {
  let loaded = dict.get(state.compositions, id) |> option.from_result
  let candidate = observation.sharing_basis(state, application.candidate)
  composition.published(candidate.composition, id)
  let state =
    runtime_state.State(
      ..state,
      booting: dict.delete(state.booting, id),
      compositions: dict.insert(state.compositions, id, candidate),
      desired: dict.delete(state.desired, id),
    )
    |> preparation.finish_commands(id, Ok(candidate))
  list.each(list.reverse(waiters), fn(answer) {
    answer.answer(Error(python.Unavailable(reason)))
  })
  process.send(application.reply, runtime_state.ApplyFailed(None, reason))
  kernels.reconcile_generation(
    state,
    id,
    generation,
    application.previous,
    fn() {
      case loaded {
        Some(loaded) -> composition.close(loaded.composition)
        None -> Nil
      }
    },
  )
  |> runtime_state.replay(id)
}

fn closed_during_reload(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  reply: Subject(runtime_state.Application),
  cleanup: fn() -> Result(Nil, String),
) -> runtime_state.State {
  process.send(
    reply,
    runtime_state.ApplyFailed(None, "the session closed during reload"),
  )
  kernels.retire_generation(state, id, generation, cleanup)
}

fn drop_forgotten(
  session: Option(runtime_state.Session),
) -> Result(Nil, String) {
  case session {
    Some(session) -> python.stop(session.kernel)
    None -> Ok(Nil)
  }
}

/// A reload that did not apply keeps the loaded composition and whichever
/// kernel actually survived; the saved selection stays for a retry.
fn failed(
  state: runtime_state.State,
  id: String,
  previous: Option(runtime_state.Session),
  waiters: List(
    runtime_state.Waiter(Result(runtime_state.Session, python.Error)),
  ),
  reason: String,
  reply: Subject(runtime_state.Application),
) -> runtime_state.State {
  let retained = surviving(previous)
  let state = case retained, previous {
    Some(session), _ -> runtime_state.holding(state, id, session)
    None, Some(_) -> {
      kernels.close_cached_at(state, id)
      runtime_state.State(
        ..state,
        compositions: dict.delete(state.compositions, id),
        desired: dict.delete(state.desired, id),
      )
    }
    None, None -> state
  }
  list.each(list.reverse(waiters), fn(answer) {
    answer.answer(Error(python.Invalid(reason)))
  })
  let state =
    preparation.finish_commands(
      state,
      id,
      dict.get(state.compositions, id) |> result.replace_error(reason),
    )
  process.send(reply, runtime_state.ApplyFailed(retained, reason))
  runtime_state.generation_over(state, id)
}

fn published(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  fresh: runtime_state.Cached,
  replacement: Option(runtime_state.Session),
  waiters: List(
    runtime_state.Waiter(Result(runtime_state.Session, python.Error)),
  ),
  reply: Subject(runtime_state.Application),
) -> runtime_state.State {
  admission.release_generation(state.admission, generation)
  kernels.close_cached_at(state, id)
  composition.published(fresh.composition, id)
  let fresh = observation.sharing_basis(state, fresh)
  // The reload's own discovery supersedes any retained observation.
  let state =
    runtime_state.State(
      ..state,
      compositions: dict.insert(state.compositions, id, fresh),
      desired: dict.delete(state.desired, id),
    )
    |> preparation.finish_commands(id, Ok(fresh))
  let carried_warnings = case replacement {
    Some(runtime_state.Session(origin: runtime_state.Upgraded(carried), ..)) ->
      list.map(carried.saved.missed, fn(item) { item.0 <> ": " <> item.1 })
    _ -> []
  }
  process.send(
    reply,
    runtime_state.Applied(
      replacement,
      composition.definitions(fresh.composition),
      fresh.loaded_revision,
      list.append(composition.warnings(fresh.composition), carried_warnings),
    ),
  )
  preparation.settled(state, id, generation, fresh, replacement, waiters)
}
