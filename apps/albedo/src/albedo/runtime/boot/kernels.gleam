//// Kernel plumbing for the runtime actor: opening, resuming, and ending a
//// session's Python kernel, and the routes a kernel's host calls come in on.

import albedo/platform/network/webhook_intake
import albedo/telemetry/delivery

import albedo/assembly/composition/composition
import albedo/kernel as python
import albedo/kernel/link
import albedo/kernel/process/restart_log
import albedo/kernel/protocol/cell_media
import albedo/kernel/resources as kernel_resources
import albedo/platform/bus/bus
import albedo/platform/refusal
import albedo/records/commands/shell_commands
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/records/storage/mail
import albedo/records/storage/sessions/family as daemon_family
import albedo/records/transfer/forwarding
import albedo/records/transfer/moves
import albedo/runtime/admission
import albedo/runtime/services/command_state
import albedo/runtime/services/session_control
import albedo/runtime/state as runtime_state
import albedo/workspace/worktree
import albedo_env/log
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/host
import albedo_sdk/location
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// End the kernel process only: the prepared composition, and any managed
/// resources it holds, stay ready for the next open.
pub fn drop_kernel(context: String, kernel: python.Kernel) -> Nil {
  case python.stop(kernel) {
    Ok(_) -> Nil
    Error(report) -> log.warning(context <> ": " <> report)
  }
}

/// Whether a kernel that survived a failed swap can still be kept. One whose
/// shutdown had already begun cannot serve again, so it is stopped again
/// rather than handed back to wait out every cell's deadline.
pub fn survives(context: String, kernel: python.Kernel) -> Bool {
  case python.alive(kernel), python.stopped(kernel) {
    True, False -> True
    True, True -> {
      drop_kernel(context, kernel)
      False
    }
    False, _ -> False
  }
}

pub fn close_cached_at(state: runtime_state.State, id: String) -> Nil {
  case dict.get(state.compositions, id) {
    Ok(cached) -> composition.close(cached.composition)
    Error(_) -> Nil
  }
}

pub fn checked_id(id: String) -> Result(String, python.Error) {
  use <- bool.guard(
    when: string.trim(id) == "" || string.code_unit_size(id) > 256,
    return: Error(python.Invalid("session id must be nonempty and <= 256 bytes")),
  )
  Ok(id)
}

pub fn kernel_routes(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
) -> fn(String, Dynamic) -> String {
  // Each RPC copies this closure. Capture routes and context, not cached.
  let runtime_state.Cached(
    cwd: workspace,
    composition: composed,
    followers: followers,
    peers: peers,
    ..,
  ) = cached
  let routes = [
    hook.route(composition.hooks(composed, id, workspace)),
    ..composition.routes(composed)
  ]
  let extensions = composition.extensions(composed)
  let keys = extension.key_environment(extensions)
  let context =
    host.Context(
      inbox.extension_inbox(),
      mail.letters(),
      id,
      workspace,
      extension.session_searches(extensions, owner, id),
      fn() { Ok(extension.finders(extensions, owner, id, keys)) },
      worktree.capability(extension.worktree_providers(extensions), followers),
      extension.imagegens(extensions),
      fn(text) { bus.progress(id, text) },
      fn(command, offset, limit) {
        shell_commands.output(owner, id, command, offset, limit)
        |> result.map_error(fn(error) {
          // The kernel's binding has always been told the code of these two.
          case error {
            refusal.InvalidShellOutputRange | refusal.ShellCommandNotFound ->
              refusal.failure(error).code
            _ -> refusal.explain(error)
          }
        })
      },
      fn(to, body, kind) { forwarding.send(owner, id, to, body, kind) },
      fn(session, path, body) { moves.ask_moved(owner, session, path, body) },
      daemon_family.correspondents(owner),
      command_state.context(id),
      session_control.call,
      fn(cell, bytes) { cell_media.stage(owner, id, cell, bytes) },
      kernel_resources.capability(),
      worktree.origins(),
      peers,
      bus.invalidate,
      extension.unscoped(owner),
      webhook_intake.port,
    )
  fn(method, args) { delivery.handle(routes, context, method, args) }
}

/// Boot a kernel over one composition. A failed boot keeps the composition:
/// it is valid, and the next open retries only the kernel.
pub fn open_with_spare(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  spare: Option(python.Spare),
) -> Result(runtime_state.Session, python.Error) {
  use _ <- result.try(case location.parse(cached.cwd) {
    Ok(location.Remote(..)) ->
      case conversation.handoff_pending(owner, id) {
        Ok(False) -> Ok(Nil)
        _ -> Error(python.Unavailable("the kernel handoff is not confirmed"))
      }
    _ -> Ok(Nil)
  })
  python.open_with_spare(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
    spare,
  )
  |> result.map(fn(opened) {
    let origin = case opened.1 {
      python.Attached -> runtime_state.Resumed
      python.Booted(lost_jobs, loss_reason, unreachable, fallback) ->
        runtime_state.Fresh(lost_jobs, loss_reason, unreachable, fallback)
    }
    attached_session(owner, id, cached, opened.0, origin)
  })
}

fn attached_session(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  kernel: python.Kernel,
  origin: runtime_state.Origin,
) -> runtime_state.Session {
  // Restrict only after the owner has installed this composition's routes.
  // A missed optimization leaves the kernel reporting every call.
  case composition.inner_hook_calls(cached.composition) {
    Some(names) -> {
      let _configured = python.configure_hooks(kernel, Some(names))
      Nil
    }
    None -> Nil
  }
  session_over(owner, id, cached, kernel, origin)
}

pub fn session_over(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  kernel: python.Kernel,
  origin: runtime_state.Origin,
) -> runtime_state.Session {
  runtime_state.Session(
    id,
    cached.cwd,
    kernel,
    owner,
    cached.composition,
    cached.instructions,
    cached.context,
    origin,
    cached.compaction_policy,
  )
}

/// Swap a stale kernel for one on the current bundle and modules, carrying
/// its namespace: the session over the new kernel, and what came across.
pub fn upgrade(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  kernel: python.Kernel,
) -> Result(#(runtime_state.Session, python.Carried), python.UpgradeFailure) {
  python.upgrade(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
    kernel,
  )
  |> result.map(fn(upgraded) {
    let #(kernel, carried) = upgraded
    #(
      attached_session(
        owner,
        id,
        cached,
        kernel,
        runtime_state.Upgraded(carried),
      ),
      carried,
    )
  })
}

/// The session's recorded kernel attached again, or None when it is gone.
pub fn resume_kernel(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
) -> Option(runtime_state.Session) {
  python.resume(
    owner,
    id,
    cached.cwd,
    kernel_routes(owner, id, cached),
    composition.python_modules(cached.composition),
  )
  |> option.map(fn(kernel) {
    attached_session(owner, id, cached, kernel, runtime_state.Resumed)
  })
}

/// Reserve the session until its stop and resource cleanup have finished.
pub fn begin_stop(
  state: runtime_state.State,
  id: String,
  action: runtime_state.StopAction,
) -> runtime_state.State {
  let generation = reference.new()
  let current = dict.get(state.sessions, id) |> option.from_result
  let cached = dict.get(state.compositions, id) |> option.from_result
  let owner = state.ledger
  let retry = dict.has_key(state.failed_stops, id)
  let failed_cleanups =
    dict.get(state.failed_stops, id)
    |> result.unwrap(dict.new())
    |> dict.values
    |> list.filter_map(fn(failure) { failure.cleanup |> option.to_result(Nil) })
  let detach =
    state.detaching
    && case action {
      runtime_state.ForgetKernel(_) | runtime_state.ForgetOwned(_) -> True
      runtime_state.RetireKernel
      | runtime_state.ResetOwned(..)
      | runtime_state.ResetKernel(..)
      | runtime_state.RestartKernel(..)
      | runtime_state.DeleteKernel(..) -> False
    }
  let close = case action {
    runtime_state.ResetKernel(_)
    | runtime_state.ResetOwned(_)
    | runtime_state.RestartKernel(_)
    | runtime_state.RetireKernel -> False
    runtime_state.ForgetOwned(..)
    | runtime_state.ForgetKernel(..)
    | runtime_state.DeleteKernel(..) -> True
  }
  let run = fn() {
    execute_stop(
      owner,
      id,
      current,
      cached,
      action,
      retry,
      detach,
      close,
      failed_cleanups,
    )
  }
  enqueue_stop(state, id, generation, action, run, None)
}

fn execute_stop(
  owner: store.Store,
  id: String,
  current: Option(runtime_state.Session),
  cached: Option(runtime_state.Cached),
  action: runtime_state.StopAction,
  retry: Bool,
  detach: Bool,
  close: Bool,
  failed_cleanups: List(fn() -> Result(Nil, String)),
) -> Result(Nil, String) {
  use lost_retired <- result.try(
    list.try_fold(failed_cleanups, False, fn(lost, cleanup) {
      case cleanup() {
        Ok(Nil) -> Ok(lost)
        Error("kernel lost before its processes could be supervised") ->
          Ok(True)
        Error(reason) -> Error(reason)
      }
    }),
  )
  use _ <- result.try(case lost_retired {
    True -> python.stop_recorded(owner, id)
    False -> Ok(Nil)
  })
  let forget_lost = case action {
    runtime_state.DeleteKernel(..) | runtime_state.RestartKernel(..) -> True
    runtime_state.RetireKernel
    | runtime_state.ResetOwned(..)
    | runtime_state.ForgetOwned(..)
    | runtime_state.ResetKernel(..)
    | runtime_state.ForgetKernel(..) -> False
  }
  use _ <- result.try(stop_current_or_recorded(
    owner,
    id,
    current,
    forget_lost || retry,
    detach,
  ))
  use _ <- result.try(case forget_lost {
    True -> link.forget_lost(owner, id)
    False -> Ok(Nil)
  })
  case cached, close {
    Some(cached), True -> composition.close(cached.composition)
    _, _ -> Nil
  }
  Ok(Nil)
}

fn stop_current_or_recorded(
  owner: store.Store,
  id: String,
  current: Option(runtime_state.Session),
  stop_recorded: Bool,
  detach: Bool,
) -> Result(Nil, String) {
  case current {
    Some(session) if detach -> {
      python.detach(session.kernel)
      Ok(Nil)
    }
    Some(session) -> stop_session_kernel(owner, id, session.kernel)
    None if stop_recorded -> python.stop_recorded(owner, id)
    None -> Ok(Nil)
  }
}

fn stop_session_kernel(
  owner: store.Store,
  id: String,
  kernel: python.Kernel,
) -> Result(Nil, String) {
  use <- bool.lazy_guard(when: !python.alive(kernel), return: fn() {
    python.stop_recorded(owner, id)
  })
  case python.stop(kernel) {
    Ok(_) -> Ok(Nil)
    // The owner can exit during the call (a cell's forced stop ends
    // it); its recorded processes are then supervised directly.
    Error(reason) ->
      case python.alive(kernel) {
        True -> Error(reason)
        False -> python.stop_recorded(owner, id)
      }
  }
}

/// Retire an orphaned worker result through the same bounded stop admission.
pub fn retire(
  state: runtime_state.State,
  id: String,
  cleanup: fn() -> Result(Nil, String),
) -> runtime_state.State {
  enqueue_stop(
    state,
    id,
    reference.new(),
    runtime_state.RetireKernel,
    cleanup,
    None,
  )
}

pub fn retire_generation(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  cleanup: fn() -> Result(Nil, String),
) -> runtime_state.State {
  enqueue_stop(
    state,
    id,
    reference.new(),
    runtime_state.RetireKernel,
    cleanup,
    Some(generation),
  )
}

/// Stop the known and recorded kernel after work ended without reporting,
/// retaining the generation's cleanup credit. `after` runs once the stop has
/// been attempted. An unconfirmed stop fences the session through
/// `failed_stops` until a later stop confirms.
pub fn reconcile_generation(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  known: Option(runtime_state.Session),
  after: fn() -> Nil,
) -> runtime_state.State {
  reconcile_held(state, id, Some(generation), known, after)
}

fn stop_live_driver(kernel: python.Kernel) -> Result(Nil, String) {
  use <- bool.guard(when: !python.alive(kernel), return: Ok(Nil))
  case python.stop(kernel) {
    Ok(_) -> Ok(Nil)
    Error(reason) ->
      case python.alive(kernel) {
        True -> Error(reason)
        False -> Ok(Nil)
      }
  }
}

fn reconcile_held(
  state: runtime_state.State,
  id: String,
  credit: Option(Reference),
  known: Option(runtime_state.Session),
  after: fn() -> Nil,
) -> runtime_state.State {
  let owner = state.ledger
  enqueue_stop(
    state,
    id,
    reference.new(),
    runtime_state.RetireKernel,
    fn() {
      let known_stopped = case known {
        Some(session) -> stop_live_driver(session.kernel)
        None -> Ok(Nil)
      }
      let stopped = python.stop_recorded(owner, id)
      after()
      case known_stopped, stopped {
        Error(reason), _ -> Error(reason)
        _, outcome -> outcome
      }
    },
    credit,
  )
}

fn enqueue_stop(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  action: runtime_state.StopAction,
  run: fn() -> Result(Nil, String),
  credit: Option(Reference),
) -> runtime_state.State {
  let #(reconciles, cleanup) = case action {
    runtime_state.RetireKernel -> #([], Some(run))
    runtime_state.ResetOwned(..)
    | runtime_state.ForgetOwned(..)
    | runtime_state.ResetKernel(..)
    | runtime_state.RestartKernel(..)
    | runtime_state.ForgetKernel(..)
    | runtime_state.DeleteKernel(..) -> #(
      dict.get(state.failed_stops, id) |> result.unwrap(dict.new()) |> dict.keys,
      None,
    )
  }
  runtime_state.State(
    ..state,
    stopping: dict.insert(
      state.stopping,
      id,
      dict.get(state.stopping, id)
        |> result.unwrap(dict.new())
        |> dict.insert(
          generation,
          runtime_state.Stopping(
            generation,
            action,
            reconciles,
            cleanup,
            credit,
          ),
        ),
    ),
  )
  |> runtime_state.enqueue(runtime_state.StopKernel(id, generation, run))
}

pub fn stopped(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  outcome: Result(Nil, String),
) -> runtime_state.State {
  case dict.get(state.stopping, id) |> result.try(dict.get(_, generation)) {
    Ok(stopping) -> settle_stopped(state, id, generation, stopping, outcome)
    _ -> state
  }
}

fn settle_stopped(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  stopping: runtime_state.Stopping,
  outcome: Result(Nil, String),
) -> runtime_state.State {
  let runtime_state.Stopping(_, action, reconciles, cleanup, credit) = stopping
  // Read before the stop clears it: a deleted session's line names the
  // instance the runtime still held. A session whose kernel the runtime
  // does not hold writes nothing here: it never had one to stop.
  let held = case action {
    runtime_state.DeleteKernel(_) -> dict.get(state.sessions, id)
    runtime_state.RetireKernel
    | runtime_state.ResetOwned(..)
    | runtime_state.ForgetOwned(..)
    | runtime_state.ResetKernel(..)
    | runtime_state.RestartKernel(..)
    | runtime_state.ForgetKernel(..) -> Error(Nil)
  }
  let pending =
    dict.get(state.stopping, id)
    |> result.unwrap(dict.new())
    |> dict.delete(generation)
  let state =
    runtime_state.State(..state, stopping: case dict.size(pending) {
      0 -> dict.delete(state.stopping, id)
      _ -> dict.insert(state.stopping, id, pending)
    })
  release_stop_credits(state, id, outcome, reconciles, credit)
  let state =
    update_stop_state(
      state,
      id,
      generation,
      action,
      reconciles,
      cleanup,
      credit,
      outcome,
    )
  notify_stop_action(action, id, held, outcome)
  case dict.has_key(state.stopping, id) {
    True -> state
    False -> runtime_state.replay(state, id)
  }
}

fn release_stop_credits(
  state: runtime_state.State,
  id: String,
  outcome: Result(Nil, String),
  reconciles: List(Reference),
  credit: Option(Reference),
) -> Nil {
  case outcome {
    Error(_) -> Nil
    Ok(_) -> {
      release_credit(state.admission, credit)
      dict.get(state.failed_stops, id)
      |> result.unwrap(dict.new())
      |> dict.to_list
      |> list.each(fn(entry) {
        case list.contains(reconciles, entry.0) {
          True -> release_credit(state.admission, entry.1.credit)
          False -> Nil
        }
      })
    }
  }
}

fn update_stop_state(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  action: runtime_state.StopAction,
  reconciles: List(Reference),
  cleanup: Option(fn() -> Result(Nil, String)),
  credit: Option(Reference),
  outcome: Result(Nil, String),
) -> runtime_state.State {
  let failures = dict.get(state.failed_stops, id) |> result.unwrap(dict.new())
  let failures = case outcome {
    Ok(_) ->
      list.fold(reconciles, failures, fn(remaining, ref) {
        dict.delete(remaining, ref)
      })
    Error(_) ->
      case action {
        runtime_state.RetireKernel -> failures
        runtime_state.ResetOwned(..)
        | runtime_state.ForgetOwned(..)
        | runtime_state.ResetKernel(..)
        | runtime_state.RestartKernel(..)
        | runtime_state.ForgetKernel(..)
        | runtime_state.DeleteKernel(..) ->
          dict.filter(failures, fn(_, failure) { failure.cleanup != None })
      }
  }
  let state =
    runtime_state.State(..state, failed_stops: case dict.size(failures) {
      0 -> dict.delete(state.failed_stops, id)
      _ -> dict.insert(state.failed_stops, id, failures)
    })
  case outcome {
    Error(reason) ->
      runtime_state.State(
        ..state,
        failed_stops: dict.insert(
          state.failed_stops,
          id,
          dict.insert(
            failures,
            generation,
            runtime_state.FailedStop(reason, cleanup, credit),
          ),
        ),
      )
    Ok(_) -> clear_stopped_session(state, id, action)
  }
}

fn clear_stopped_session(
  state: runtime_state.State,
  id: String,
  action: runtime_state.StopAction,
) -> runtime_state.State {
  let state = case action {
    runtime_state.RetireKernel -> state
    runtime_state.ResetOwned(..)
    | runtime_state.ForgetOwned(..)
    | runtime_state.ResetKernel(..)
    | runtime_state.RestartKernel(..)
    | runtime_state.ForgetKernel(..)
    | runtime_state.DeleteKernel(..) -> runtime_state.without_session(state, id)
  }
  case action {
    runtime_state.ResetKernel(_)
    | runtime_state.ResetOwned(_)
    | runtime_state.RestartKernel(_)
    | runtime_state.RetireKernel -> state
    runtime_state.ForgetOwned(..)
    | runtime_state.ForgetKernel(..)
    | runtime_state.DeleteKernel(..) -> runtime_state.unloaded(state, id)
  }
}

fn notify_stop_action(
  action: runtime_state.StopAction,
  id: String,
  held: Result(runtime_state.Session, Nil),
  outcome: Result(Nil, String),
) -> Nil {
  case action {
    runtime_state.ResetOwned(ticket) | runtime_state.ForgetOwned(ticket) -> {
      log_stop_error("kernel release", id, outcome)
      admission.complete(ticket, fn() { Nil })
    }
    runtime_state.RetireKernel -> log_stop_error("kernel cleanup", id, outcome)
    runtime_state.DeleteKernel(reply) -> {
      // A deleted session's kernel goes with it; the line names the
      // instance the runtime still held, when it held one.
      case held {
        Ok(session) ->
          restart_log.log(restart_log.describe(
            id,
            instance(session),
            None,
            restart_log.User,
            None,
          ))
        Error(_) -> Nil
      }
      process.send(reply, outcome)
    }
    runtime_state.ResetKernel(reply) | runtime_state.ForgetKernel(reply) -> {
      log_stop_error("kernel release", id, outcome)
      process.send(reply, Nil)
    }
    runtime_state.RestartKernel(answer) -> {
      log_stop_error("kernel restart", id, outcome)
      answer(outcome)
    }
  }
}

fn log_stop_error(
  label: String,
  id: String,
  outcome: Result(Nil, String),
) -> Nil {
  case outcome {
    Error(reason) -> log.warning(label <> " " <> id <> ": " <> reason)
    Ok(_) -> Nil
  }
}

/// A held session's kernel instance id. A stopped or halted driver is read
/// from the facts it last published, never asked, so this cannot wait inside
/// the runtime.
fn instance(session: runtime_state.Session) -> Option(String) {
  python.instance(session.kernel)
}

fn release_credit(pool: admission.Pool, credit: Option(Reference)) -> Nil {
  case credit {
    Some(generation) -> admission.release_generation(pool, generation)
    None -> Nil
  }
}
