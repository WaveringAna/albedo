//// Actor message loop, request admission gating, and dispatch for `runtime`.

import albedo/composition/selection
import albedo/kernel as python
import albedo/runtime/admission
import albedo/runtime/boot
import albedo/runtime/catalog as session_catalog
import albedo/runtime/kernels
import albedo/runtime/observation
import albedo/runtime/preparation
import albedo/runtime/reload
import albedo/runtime/requests
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo/runtime/upgrade
import albedo_env/log
import albedo_sdk/extension
import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Subject}
import gleam/erlang/reference
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string

fn continue(state: runtime_state.State) -> actor.Next(runtime_state.State, a) {
  admission.retain_resources(
    state.admission,
    list.append(dict.keys(state.compositions), dict.keys(state.sessions))
      |> list.append(dict.keys(state.booting))
      |> list.append(dict.keys(state.stopping))
      |> list.append(dict.keys(state.failed_stops))
      |> list.append(
        dict.values(state.working)
        |> list.filter_map(fn(work) {
          work.request
          |> option.to_result(Nil)
          |> result.try(runtime_state.work_session)
        }),
      ),
  )
  case state.shutdown {
    Some(runtime_state.ShutdownRequest(reply, deadline)) if !state.closing ->
      case
        dict.size(state.booting) == 0
        && dict.size(state.stopping) == 0
        && state.observing == 0
        && dict.size(state.warming) == 0
      {
        True ->
          actor.continue(
            runtime_state.State(
              ..boot.shutdown(state, reply, deadline),
              closing: True,
            ),
          )
        False -> actor.continue(state)
      }
    _ -> actor.continue(state)
  }
}

pub fn handle(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  let state =
    runtime_state.State(
      ..state,
      current: None,
      requests: dict.filter(state.requests, fn(ticket, _) {
        admission.retained(ticket)
      }),
      withdrawn: list.filter(state.withdrawn, admission.retained),
    )
  let state =
    list.fold(dict.keys(state.requests), state, fn(state, ticket) {
      case admission.live(ticket) || list.contains(state.withdrawn, ticket) {
        True -> state
        False -> requests.cancel(state, ticket)
      }
    })
  case message {
    runtime_state.Submitted(ticket, request) ->
      case
        admission.live(ticket)
        || dict.has_key(state.requests, ticket)
        && requests.preserves_intent(request)
      {
        True ->
          handle_request(
            runtime_state.State(
              ..state,
              current: Some(ticket),
              requests: dict.insert(state.requests, ticket, request),
            ),
            request,
          )
        False -> {
          admission.release(ticket)
          continue(state)
        }
      }
    runtime_state.CancelSubmitted(ticket) ->
      continue(requests.cancel(state, ticket) |> boot.boot_next)
    _ -> handle_request(state, message)
  }
}

fn handle_request(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  let unavailable = unavailable_reason(state, message)
  case unavailable {
    Some(reason) ->
      case refuse(state, message, reason) {
        True -> continue(state)
        False -> dispatch(state, message)
      }
    None ->
      case message {
        runtime_state.Open(id, cwd, answer) ->
          case
            !dict.has_key(state.stopping, id)
            && !dict.has_key(state.deferred, id)
            && option.is_some(runtime_state.stop_failure(state, id))
          {
            True ->
              continue(reconcile_open(state, id, cwd, answer) |> boot.boot_next)
            False -> dispatch(state, message)
          }
        _ -> dispatch(state, message)
      }
  }
}

fn unavailable_reason(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> Option(String) {
  use <- bool.guard(
    when: option.is_some(state.shutdown),
    return: Some("runtime is shutting down"),
  )
  case message {
    runtime_state.Open(id, ..) -> open_stop_failure(state, id)
    runtime_state.Upgrade(id, ..)
    | runtime_state.Reattach(id, ..)
    | runtime_state.Reload(id, ..)
    | runtime_state.ReloadDesired(id, ..) ->
      runtime_state.stop_failure(state, id)
      |> option.map(fn(reason) {
        "previous kernel stop is unconfirmed: " <> reason
      })
    _ -> None
  }
}

fn open_stop_failure(state: runtime_state.State, id: String) -> Option(String) {
  use <- bool.guard(
    when: dict.has_key(state.stopping, id) || dict.has_key(state.deferred, id),
    return: None,
  )
  use reason <- option.then(runtime_state.stop_failure(state, id))
  use <- bool.guard(when: !live_unstopped_kernel(state, id), return: None)
  Some("previous kernel stop is unconfirmed: " <> reason)
}

fn live_unstopped_kernel(state: runtime_state.State, id: String) -> Bool {
  case dict.get(state.sessions, id) {
    Ok(session) ->
      python.alive(session.kernel) && !python.stopped(session.kernel)
    Error(Nil) -> False
  }
}

fn reconcile_open(
  state: runtime_state.State,
  id: String,
  cwd: String,
  answer: fn(Result(runtime_state.Session, python.Error)) -> Nil,
) -> runtime_state.State {
  let self = state.self
  let ticket = state.current
  kernels.begin_stop(
    state,
    id,
    runtime_state.RestartKernel(fn(outcome) {
      case outcome {
        Ok(Nil) ->
          process.send(self, case ticket {
            Some(ticket) ->
              runtime_state.Submitted(
                ticket,
                runtime_state.Open(id, cwd, answer),
              )
            None -> runtime_state.Open(id, cwd, answer)
          })
        Error(reason) ->
          answer(
            Error(python.Unavailable(
              "previous kernel stop is unconfirmed: " <> reason,
            )),
          )
      }
    }),
  )
}

fn refuse(
  state: runtime_state.State,
  message: runtime_state.Message,
  reason: String,
) -> Bool {
  case message {
    runtime_state.Open(_, _, answer) -> {
      answer(Error(python.Unavailable(reason)))
      True
    }
    runtime_state.Upgrade(_, answer) -> {
      answer(Error(reason))
      True
    }
    runtime_state.Reload(id, _, _, reply)
    | runtime_state.ReloadDesired(id, _, reply) -> {
      process.send(
        reply,
        runtime_state.ApplyFailed(
          dict.get(state.sessions, id) |> option.from_result,
          reason,
        ),
      )
      True
    }
    runtime_state.Reattach(_, _, reply)
    | runtime_state.Reset(_, reply)
    | runtime_state.Forget(_, reply) -> {
      process.send(reply, Nil)
      True
    }
    runtime_state.Restart(_, answer) -> {
      answer(Error(reason))
      True
    }
    runtime_state.Delete(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.WhenPressed(answer) -> {
      answer(False)
      True
    }
    runtime_state.Peek(_, _, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.Prepare(_, _, answer) -> {
      answer(Error(python.Unavailable(reason)))
      True
    }
    _ -> refuse_observation(message, reason)
  }
}

fn refuse_observation(message: runtime_state.Message, reason: String) -> Bool {
  case message {
    runtime_state.ObserveComposition(_, _, reply) -> {
      process.send(reply, Error(session_catalog.Failed(reason)))
      True
    }
    runtime_state.ObserveCatalog(_, _, reply) -> {
      process.send(reply, Error(session_catalog.Failed(reason)))
      True
    }
    runtime_state.ObserveLoaded(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.Summaries(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    runtime_state.LinkedSummaries(_, reply) -> {
      process.send(reply, Error(reason))
      True
    }
    _ -> False
  }
}

fn dispatch(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  case settling(state, message) {
    Some(id) ->
      continue(
        runtime_state.defer(state, id, case state.current {
          Some(ticket) -> runtime_state.Submitted(ticket, message)
          None -> message
        }),
      )
    None -> serve(state, message)
  }
}

/// The session a composition change targets while its kernel is booting,
/// attaching, or being swapped: the change waits for it (see `deferred`).
fn settling(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> Option(String) {
  case message {
    runtime_state.RequiredReset(id)
    | runtime_state.RequiredForget(id)
    | runtime_state.Open(id, ..)
    | runtime_state.Upgrade(id, ..)
    | runtime_state.Peek(id, ..)
    | runtime_state.Prepare(id, ..)
    | runtime_state.Reattach(id, ..)
    | runtime_state.Reset(id, ..)
    | runtime_state.Restart(id, ..)
    | runtime_state.Forget(id, ..)
    | runtime_state.Delete(id, ..) ->
      option_if(session_settling(state, id, waits_for_boot(message)), id)
    runtime_state.Reload(id, ..) | runtime_state.ReloadDesired(id, ..) ->
      option_if(reload_settling(state, id), id)
    _ -> None
  }
}

fn waits_for_boot(message: runtime_state.Message) -> Bool {
  case message {
    runtime_state.RequiredReset(..)
    | runtime_state.RequiredForget(..)
    | runtime_state.Reset(..)
    | runtime_state.Restart(..)
    | runtime_state.Forget(..)
    | runtime_state.Delete(..) -> True
    _ -> False
  }
}

fn session_settling(
  state: runtime_state.State,
  id: String,
  include_booting: Bool,
) -> Bool {
  runtime_state.discarding(state, id)
  || dict.has_key(state.stopping, id)
  || dict.has_key(state.deferred, id)
  || { include_booting && dict.has_key(state.booting, id) }
}

fn reload_settling(state: runtime_state.State, id: String) -> Bool {
  dict.has_key(state.booting, id)
  || dict.has_key(state.stopping, id)
  || dict.has_key(state.deferred, id)
}

fn option_if(when: Bool, value: a) -> Option(a) {
  use <- bool.guard(!when, None)
  Some(value)
}

fn serve(
  state: runtime_state.State,
  message: runtime_state.Message,
) -> actor.Next(runtime_state.State, a) {
  case message {
    runtime_state.FillSpares ->
      continue(boot.boot_next(runtime_state.State(..state, spare_retry: False)))
    runtime_state.SpareReady(ticket, result) ->
      continue(boot.spare_ready(state, ticket, result) |> boot.boot_next)
    runtime_state.SpareAbandoned(ticket) ->
      continue(boot.spare_abandoned(state, ticket) |> boot.boot_next)
    runtime_state.SpareStopped(ticket, spare, outcome) ->
      spare_stopped(state, ticket, spare, outcome)
    runtime_state.SpareAvailable(reply) -> {
      process.send(reply, list.any(state.spares, python.spare_current))
      continue(boot.boot_next(state))
    }
    runtime_state.WhenPressed(answer) -> {
      answer(boot.pressed(state))
      continue(state)
    }
    runtime_state.WantSpares -> request_spares(state)
    runtime_state.SparesQuiet ->
      continue(boot.spares_quiet(state) |> boot.boot_next)
    runtime_state.Open(id, cwd, answer) -> handle_open(state, id, cwd, answer)
    runtime_state.Composed(id, generation, prepared) ->
      continue(
        preparation.composed(state, id, generation, prepared) |> boot.boot_next,
      )
    runtime_state.Booted(id, generation, result) ->
      continue(
        preparation.booted(state, id, generation, result) |> boot.boot_next,
      )
    runtime_state.Upgrade(id, answer) ->
      continue(
        upgrade.start_kernel_upgrade(boot.invalidate_spares(state), id, answer)
        |> boot.boot_next,
      )
    runtime_state.UpgradedKernel(id, generation, previous, outcome, answer) ->
      continue(
        upgrade.kernel_upgraded(
          state,
          id,
          generation,
          previous,
          outcome,
          answer,
        )
        |> boot.boot_next,
      )
    runtime_state.Reload(id, cwd, change, reply) ->
      continue(
        reload.reload(boot.invalidate_spares(state), id, cwd, change, reply)
        |> boot.boot_next,
      )
    runtime_state.ReloadDesired(id, cwd, reply) ->
      continue(
        reload.start_desired_reload(
          boot.invalidate_spares(state),
          id,
          cwd,
          reply,
        )
        |> boot.boot_next,
      )
    runtime_state.Recomposed(id, generation, previous, outcome, reply) ->
      continue(
        reload.recomposed(state, id, generation, previous, outcome, reply)
        |> boot.boot_next,
      )
    runtime_state.ReloadFinished(id, generation, application, outcome) ->
      continue(
        reload.settle(state, id, generation, application, outcome)
        |> boot.boot_next,
      )
    runtime_state.ObserveComposition(home, id, reply) ->
      continue(
        runtime_state.State(
          ..state,
          waiting: list.append(state.waiting, [
            runtime_state.Observe(
              id,
              home,
              runtime_state.CompositionReply(reply),
              2,
              state.current,
            ),
          ]),
        )
        |> boot.boot_next,
      )
    runtime_state.ObserveCatalog(home, id, reply) ->
      continue(
        runtime_state.State(
          ..state,
          waiting: list.append(state.waiting, [
            runtime_state.Observe(
              id,
              home,
              runtime_state.CatalogReply(reply),
              2,
              state.current,
            ),
          ]),
        )
        |> boot.boot_next,
      )
    runtime_state.Observed(
      id,
      home,
      retries,
      captured,
      discovered,
      reply,
      observed,
    ) ->
      handle_observed(
        state,
        id,
        home,
        retries,
        captured,
        discovered,
        reply,
        observed,
      )
    runtime_state.ObserveLoaded(id, reply) -> {
      process.send(reply, observation.observe_loaded_state(state, id))
      continue(state)
    }
    runtime_state.LoadedIDs(reply) -> {
      process.send(reply, dict.keys(state.compositions))
      continue(state)
    }
    runtime_state.HeldKernels(reply) -> {
      process.send(reply, dict.to_list(state.sessions))
      continue(state)
    }
    runtime_state.PeekPrompt(id, reply) -> {
      process.send(
        reply,
        dict.get(state.compositions, id)
          |> result.map(fn(cached) {
            Some(#(string.concat(cached.instructions), cached.context))
          })
          |> result.unwrap(None),
      )
      continue(state)
    }
    runtime_state.Summaries(id, reply) -> reply_summaries(state, id, reply)
    runtime_state.LinkedSummaries(ids, reply) ->
      reply_linked_summaries(state, ids, reply)
    runtime_state.Peek(id, cwd, reply) ->
      continue(preparation.peek(state, id, cwd, reply) |> boot.boot_next)
    runtime_state.Prepare(id, cwd, answer) ->
      continue(
        preparation.prepare_only(state, id, cwd, answer) |> boot.boot_next,
      )
    runtime_state.RequiredReset(id) | runtime_state.RequiredForget(id) ->
      begin_required_cleanup(state, message, id)
    runtime_state.Reset(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.ResetKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Restart(id, answer) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.RestartKernel(answer))
        |> boot.boot_next,
      )
    runtime_state.Forget(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.ForgetKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Delete(id, reply) ->
      continue(
        kernels.begin_stop(state, id, runtime_state.DeleteKernel(reply))
        |> boot.boot_next,
      )
    runtime_state.Stopped(id, generation, outcome) ->
      continue(
        kernels.stopped(state, id, generation, outcome) |> boot.boot_next,
      )
    runtime_state.Stop(reply, deadline) ->
      begin_shutdown(state, reply, deadline)
    runtime_state.ShutdownComplete(reply, outcome) ->
      finish_shutdown(state, reply, outcome)
    runtime_state.Detach(reply) -> {
      process.send(reply, Nil)
      continue(runtime_state.State(..state, detaching: True) |> boot.boot_next)
    }
    runtime_state.Reattach(id, cwd, reply) ->
      continue(boot.reattach(state, id, cwd, reply) |> boot.boot_next)
    runtime_state.Reattached(id, generation, cached, result, reply) ->
      continue(
        boot.reattached(state, id, generation, cached, result, reply)
        |> boot.boot_next,
      )
    // The worker waits for `settled` so whatever its result carries always
    // has an owner: the runtime once handled, else the worker's own release.
    runtime_state.Finished(ticket, result, settled) ->
      settle_worker(state, ticket, result, settled)
    runtime_state.WorkerExited(down) -> worker_exited(state, down)
    runtime_state.AdmissionSnapshot(reply) -> {
      process.send(reply, admission.snapshot(state.admission))
      continue(state)
    }
    runtime_state.AdmissionStopped ->
      actor.stop_abnormal("runtime admission owner stopped")
    runtime_state.Submitted(..) | runtime_state.CancelSubmitted(..) ->
      handle(state, message)
    runtime_state.PreparationAbandoned(request) ->
      continue(boot.preparation_abandoned(state, request) |> boot.boot_next)
    runtime_state.BootAbandoned(id, generation, spare, reason) ->
      continue(
        boot.boot_abandoned(state, id, generation, spare, reason)
        |> boot.boot_next,
      )
    runtime_state.Abandoned(request, reason) ->
      continue(boot.abandoned(state, request, reason) |> boot.boot_next)
  }
}

fn spare_stopped(
  state: runtime_state.State,
  ticket: reference.Reference,
  spare: python.Spare,
  outcome: Result(Nil, String),
) -> actor.Next(runtime_state.State, a) {
  case outcome {
    Error(reason) -> log.warning("spare stop: " <> reason)
    Ok(_) -> Nil
  }
  continue(
    runtime_state.State(
      ..state,
      warming: dict.delete(state.warming, ticket),
      retired_spares: case outcome {
        Error(_) -> [spare, ..state.retired_spares]
        Ok(_) -> state.retired_spares
      },
    )
    |> boot.boot_next,
  )
}

fn request_spares(
  state: runtime_state.State,
) -> actor.Next(runtime_state.State, a) {
  case state.current {
    Some(ticket) -> admission.complete(ticket, fn() { Nil })
    None -> Nil
  }
  continue(boot.want_spares(state) |> boot.boot_next)
}

fn reply_summaries(
  state: runtime_state.State,
  id: String,
  reply: Subject(Result(List(extension.Summary), String)),
) -> actor.Next(runtime_state.State, a) {
  let installed = shared.read(state.installed)
  let composed = case
    dict.get(state.sessions, id),
    dict.get(state.compositions, id)
  {
    Ok(session), _ -> Some(session.composition)
    _, Ok(cached) -> Some(cached.composition)
    _, _ -> None
  }
  process.send(
    reply,
    selection.summaries(
      state.ledger,
      installed.extensions,
      installed.quarantined,
      installed.default_enabled,
      id,
      composed,
    ),
  )
  continue(state)
}

fn reply_linked_summaries(
  state: runtime_state.State,
  ids: List(String),
  reply: Subject(
    Result(List(#(String, List(fn(List(String)) -> String))), String),
  ),
) -> actor.Next(runtime_state.State, a) {
  let found =
    list.map(ids, fn(id) {
      let composed = case
        dict.get(state.sessions, id),
        dict.get(state.compositions, id)
      {
        Ok(session), _ -> [session.composition]
        _, Ok(cached) -> [cached.composition]
        _, _ -> []
      }
      #(id, list.flat_map(composed, selection.linked_summaries))
    })
  process.send(reply, Ok(found))
  continue(state)
}

fn begin_required_cleanup(
  state: runtime_state.State,
  message: runtime_state.Message,
  id: String,
) -> actor.Next(runtime_state.State, a) {
  case state.current {
    Some(ticket) -> {
      let action = case message {
        runtime_state.RequiredReset(_) -> runtime_state.ResetOwned(ticket)
        _ -> runtime_state.ForgetOwned(ticket)
      }
      continue(kernels.begin_stop(state, id, action) |> boot.boot_next)
    }
    None -> {
      log.warning(
        "required runtime cleanup arrived without an admission ticket for "
        <> id,
      )
      continue(state)
    }
  }
}

fn begin_shutdown(
  state: runtime_state.State,
  reply: Subject(runtime_state.StopAnswer),
  deadline: Int,
) -> actor.Next(runtime_state.State, a) {
  case state.shutdown {
    None ->
      continue(
        runtime_state.State(
          ..state,
          shutdown: Some(runtime_state.ShutdownRequest(
            reply,
            runtime_state.stop_deadline(deadline),
          )),
        )
        |> boot.boot_next,
      )
    // A later stop joins the shutdown under the earlier of the two
    // deadlines, which the shutdown worker reads at each wait.
    Some(request) -> {
      runtime_state.tighten(request.deadline, deadline)
      continue(
        runtime_state.State(..state, shutdown_waiters: [
          reply,
          ..state.shutdown_waiters
        ]),
      )
    }
  }
}

fn finish_shutdown(
  state: runtime_state.State,
  reply: Subject(runtime_state.StopAnswer),
  outcome: Result(Nil, String),
) -> actor.Next(runtime_state.State, a) {
  case outcome {
    Error(reason) -> log.warning("runtime stop: " <> reason)
    Ok(_) -> Nil
  }
  // Released before anyone hears the answer: a caller that has it may
  // rely on the extensions being gone. One that gave up waiting still
  // gets them released, here or by the watcher if the actor crashes.
  shared.release(state.installed)
  let answer = runtime_state.RuntimeStopped(outcome)
  process.send(reply, answer)
  list.each(state.shutdown_waiters, process.send(_, answer))
  actor.stop()
}

fn settle_worker(
  state: runtime_state.State,
  ticket: reference.Reference,
  result: runtime_state.Message,
  settled: Subject(Nil),
) -> actor.Next(runtime_state.State, a) {
  case boot.finish(state, ticket, result) {
    Ok(state) -> {
      let next = serve(state, result)
      process.send(settled, Nil)
      next
    }
    Error(Nil) -> {
      process.send(settled, Nil)
      continue(state)
    }
  }
}

fn worker_exited(
  state: runtime_state.State,
  down: process.Down,
) -> actor.Next(runtime_state.State, a) {
  case boot.exited(state, down) {
    Ok(#(state, abandoned)) -> serve(state, abandoned)
    Error(Nil) -> continue(state)
  }
}

fn handle_open(
  state: runtime_state.State,
  id: String,
  cwd: String,
  answer: fn(Result(runtime_state.Session, python.Error)) -> Nil,
) -> actor.Next(runtime_state.State, a) {
  case dict.get(state.sessions, id), dict.get(state.booting, id) {
    Ok(session), _ ->
      case session.cwd == cwd, python.alive(session.kernel) {
        False, _ -> {
          answer(
            Error(python.Invalid(
              "session workspace differs; reset explicitly to change it",
            )),
          )
          continue(state)
        }
        _, False -> {
          answer(Error(python.Lost))
          continue(state)
        }
        True, True ->
          case runtime_state.upgradable(session) {
            True ->
              continue(
                upgrade.start_upgrade(state, id, session, answer)
                |> boot.boot_next,
              )
            False -> {
              answer(Ok(session))
              continue(runtime_state.holding(
                state,
                id,
                runtime_state.handed_out(session),
              ))
            }
          }
      }
    // Already on its way: wait with everyone else.
    Error(_), Ok(runtime_state.Booting(generation, waiters)) -> {
      runtime_state.bind_current(state, id, generation)
      continue(
        runtime_state.State(
          ..state,
          booting: dict.insert(
            state.booting,
            id,
            runtime_state.Booting(generation, [
              runtime_state.waiter(state, answer),
              ..waiters
            ]),
          ),
        ),
      )
    }
    Error(_), Error(_) -> {
      let generation = reference.new()
      let state =
        runtime_state.admit(state, id, generation, [
          runtime_state.waiter(state, answer),
        ])
      let state = case dict.get(state.compositions, id) {
        Ok(cached) if cached.cwd == cwd ->
          runtime_state.State(
            ..state,
            waiting: list.append(state.waiting, [
              runtime_state.BootKernel(id, generation, cached),
            ]),
          )
        _ ->
          preparation.prepare(
            state,
            id,
            cwd,
            generation,
            runtime_state.CommandsOrOpen,
          )
      }
      continue(boot.boot_next(state))
    }
  }
}

fn handle_observed(
  state: runtime_state.State,
  id: String,
  home: String,
  retries: Int,
  captured: Option(runtime_state.Cached),
  discovered: Result(runtime_state.Desired, session_catalog.Failure),
  reply: runtime_state.ObservationReply,
  observed: runtime_state.ObservationResult,
) -> actor.Next(runtime_state.State, a) {
  let state = runtime_state.State(..state, observing: state.observing - 1)
  let wanted = case requests.observation_ticket(state, reply) {
    Some(ticket) -> admission.live(ticket)
    None -> True
  }
  use <- bool.lazy_guard(when: !wanted, return: fn() {
    continue(boot.boot_next(state))
  })
  let failure = observation.observation_failure(state, id, captured, discovered)
  // An ordinary reload may settle between capture and completion. Retry
  // fresh work through admission; never publish the superseded result.
  let stale = case failure {
    Some(session_catalog.Superseded(_)) -> True
    _ -> False
  }
  use <- bool.lazy_guard(when: stale && retries > 0, return: fn() {
    continue(
      runtime_state.State(
        ..state,
        waiting: list.append(state.waiting, [
          runtime_state.Observe(
            id,
            home,
            reply,
            retries - 1,
            requests.observation_ticket(state, reply),
          ),
        ]),
      )
      |> boot.boot_next,
    )
  })
  let state = case failure, discovered {
    None, Ok(value) -> {
      let value =
        observation.shared_basis(observation.retained_basis(state), value)
      runtime_state.State(
        ..state,
        desired: dict.insert(state.desired, id, value),
      )
    }
    _, _ -> state
  }
  observation.deliver_observation(reply, observed, failure)
  continue(boot.boot_next(state))
}
