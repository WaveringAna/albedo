//// Swapping a session's stale kernel for a current one: queued for the
//// scheduler like a boot, carrying what the old namespace could, and settled
//// when the worker reports which kernel the session ends up with.

import albedo/kernel as python
import albedo/kernel/link
import albedo/runtime/boot/kernels
import albedo/runtime/boot/preparation
import albedo/runtime/state as runtime_state
import albedo_env/log
import albedo_protect
import albedo_sdk/store
import albedo_wire/sessions as wire
import gleam/bool
import gleam/dict
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// Queue the swap of a stale kernel for a current one, like a boot: whoever
/// opens the session meanwhile waits for it. A swap that cannot happen now
/// (a cell still running, a namespace that would not save) hands the old
/// kernel back, still stale, to try again at the next open.
pub fn start_upgrade(
  state: runtime_state.State,
  id: String,
  session: runtime_state.Session,
  answer: fn(Result(runtime_state.Session, python.Error)) -> Nil,
) -> runtime_state.State {
  case dict.get(state.compositions, id) {
    Error(_) -> {
      answer(Ok(runtime_state.handed_out(session)))
      state
    }
    Ok(cached) -> {
      let generation = reference.new()
      runtime_state.without_session(state, id)
      |> runtime_state.admit(id, generation, [
        runtime_state.waiter(state, answer),
      ])
      |> runtime_state.enqueue(runtime_state.SwapStale(
        id,
        generation,
        cached,
        session,
      ))
    }
  }
}

/// The swap itself, run by a scheduler worker: the session over its new
/// kernel, or over the old one when the swap must wait and it still lives.
pub fn swap_stale(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  session: runtime_state.Session,
) -> Result(runtime_state.Session, python.Error) {
  case
    albedo_protect.attempt(fn() {
      kernels.upgrade(owner, id, cached, session.kernel)
    })
  {
    Ok(Ok(#(session, _))) -> Ok(session)
    Ok(Error(error)) -> {
      log.warning(
        "kernel upgrade waits: " <> python.describe_error(error.reason),
      )
      kept_unless_gone(session, error.reason)
    }
    Error(crash) -> {
      log.error("kernel upgrade failed: " <> crash)
      kept_unless_gone(session, python.Unavailable(crash))
    }
  }
}

/// The old kernel, still stale, when it survived the failed swap.
fn kept_unless_gone(
  session: runtime_state.Session,
  error: python.Error,
) -> Result(runtime_state.Session, python.Error) {
  use <- bool.guard(
    when: kernels.survives("kernel upgrade", session.kernel),
    return: Ok(runtime_state.handed_out(session)),
  )
  Error(error)
}

pub fn start_kernel_upgrade(
  state: runtime_state.State,
  id: String,
  answer: fn(Result(runtime_state.KernelUpgrade, String)) -> Nil,
) -> runtime_state.State {
  use <- bool.lazy_guard(when: dict.has_key(state.booting, id), return: fn() {
    runtime_state.defer(state, id, runtime_state.Upgrade(id, answer))
  })
  let previous = dict.get(state.sessions, id) |> option.from_result
  case resolve_upgrade_target(state, id, previous) {
    Error(reason) -> {
      answer(Error(reason))
      state
    }
    Ok(None) -> {
      answer(
        Ok(runtime_state.KernelUpgrade(
          state: wire.KernelUpgradeResultStateUnchanged,
          old: None,
          new: None,
          session: None,
          stopped_jobs: [],
          warnings: [],
          failure: None,
        )),
      )
      state
    }
    Ok(Some(#(cwd, cached))) ->
      queue_kernel_upgrade(state, id, cwd, cached, previous, answer)
  }
}

fn resolve_upgrade_target(
  state: runtime_state.State,
  id: String,
  previous: Option(runtime_state.Session),
) -> Result(Option(#(String, Option(runtime_state.Cached))), String) {
  case previous {
    Some(_) ->
      dict.get(state.compositions, id)
      |> result.map(fn(cached) { Some(#(cached.cwd, Some(cached))) })
      |> result.replace_error("prepared composition missing")
    None -> {
      use recorded <- result.try(link.lookup(state.ledger, id))
      Ok(
        option.map(recorded, fn(record) {
          #(record.cwd, dict.get(state.compositions, id) |> option.from_result)
        }),
      )
    }
  }
}

fn queue_kernel_upgrade(
  state: runtime_state.State,
  id: String,
  cwd: String,
  cached: Option(runtime_state.Cached),
  previous: Option(runtime_state.Session),
  answer: fn(Result(runtime_state.KernelUpgrade, String)) -> Nil,
) -> runtime_state.State {
  let generation = reference.new()
  let state =
    runtime_state.without_session(state, id)
    |> runtime_state.admit(id, generation, [])
  case cached {
    Some(cached) if cached.cwd == cwd ->
      runtime_state.enqueue(
        state,
        runtime_state.UpgradeKernel(id, generation, cached, previous, answer),
      )
    _ ->
      preparation.prepare(
        state,
        id,
        cwd,
        generation,
        runtime_state.UpgradeRecorded(answer),
      )
  }
}

pub fn upgrade_value(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  previous: Option(runtime_state.Session),
) -> Result(runtime_state.KernelUpgrade, String) {
  use current <- result.try(case previous {
    Some(session) -> Ok(session)
    None ->
      kernels.resume_kernel(owner, id, cached)
      |> option.to_result("recorded kernel could not be attached")
  })
  case python.observation(current.kernel) {
    Error(_) ->
      Ok(runtime_state.KernelUpgrade(
        state: wire.KernelUpgradeResultStateFailed,
        old: None,
        new: None,
        session: Some(current),
        stopped_jobs: [],
        warnings: [],
        failure: Some("the live kernel did not answer observation"),
      ))
    Ok(old) ->
      case old.stale {
        None ->
          Ok(runtime_state.KernelUpgrade(
            state: wire.KernelUpgradeResultStateUnchanged,
            old: Some(old),
            new: Some(old),
            session: Some(current),
            stopped_jobs: [],
            warnings: [],
            failure: None,
          ))
        Some(_) -> Ok(apply_stale_upgrade(owner, id, cached, current, old))
      }
  }
}

fn apply_stale_upgrade(
  owner: store.Store,
  id: String,
  cached: runtime_state.Cached,
  current: runtime_state.Session,
  old: python.Observation,
) -> runtime_state.KernelUpgrade {
  let outcome = kernels.upgrade(owner, id, cached, current.kernel)
  let #(session, failure, restored_warnings, stopped) = case outcome {
    Ok(#(session, carried)) -> #(
      Some(session),
      None,
      list.map(carried.saved.missed, fn(item) { item.0 <> ": " <> item.1 }),
      carried.stopped_jobs,
    )
    Error(error) -> #(
      case kernels.survives("kernel upgrade", current.kernel) {
        True -> Some(current)
        False -> None
      },
      Some(python.describe_error(error.reason)),
      [],
      error.stopped_jobs,
    )
  }
  let observed =
    option.then(session, fn(value) {
      python.observation(value.kernel) |> option.from_result
    })
  let warnings =
    list.append(
      restored_warnings,
      case
        old.live_job_count > list.length(stopped)
        && { failure == None || stopped != [] }
      {
        True -> [
          "some jobs observed before upgrade have no individually reported stop identity",
        ]
        False -> []
      },
    )
  runtime_state.KernelUpgrade(
    state: case failure, observed {
      None, Some(_) -> wire.KernelUpgradeResultStateUpgraded
      _, _ -> wire.KernelUpgradeResultStateFailed
    },
    old: Some(old),
    new: observed,
    session: session,
    stopped_jobs: stopped,
    warnings: warnings,
    failure: case failure, observed {
      None, None -> Some("replacement observation unavailable")
      _, _ -> failure
    },
  )
}

pub fn kernel_upgraded(
  state: runtime_state.State,
  id: String,
  generation: Reference,
  previous: Option(runtime_state.Session),
  outcome: Result(runtime_state.KernelUpgrade, String),
  answer: fn(Result(runtime_state.KernelUpgrade, String)) -> Nil,
) -> runtime_state.State {
  case runtime_state.current_waiters(state, id, generation) {
    Error(Nil) -> {
      answer(Error("the session closed during kernel upgrade"))
      kernels.retire_generation(state, id, generation, fn() {
        discard_upgrade(previous, outcome)
      })
    }
    Ok(waiters) -> {
      let current = case outcome {
        Ok(report) -> report.session
        Error(_) -> previous
      }
      let state = case current {
        Some(session) ->
          runtime_state.holding(state, id, runtime_state.handed_out(session))
        None -> runtime_state.without_session(state, id)
      }
      let state =
        runtime_state.finish_commands(
          state,
          id,
          dict.get(state.compositions, id)
            |> result.replace_error("prepared composition is unavailable"),
        )
      answer(outcome)
      list.each(list.reverse(waiters), fn(waiter) {
        waiter.answer(case current {
          Some(session) -> Ok(session)
          None ->
            Error(python.Unavailable(
              "kernel upgrade left no attached namespace",
            ))
        })
      })
      runtime_state.generation_over(state, id)
    }
  }
}

pub fn discard_upgrade(
  previous: Option(runtime_state.Session),
  outcome: Result(runtime_state.KernelUpgrade, String),
) -> Result(Nil, String) {
  let session = case outcome {
    Ok(report) -> report.session
    Error(_) -> previous
  }
  case session {
    Some(session) -> python.stop(session.kernel)
    None -> Ok(Nil)
  }
}
