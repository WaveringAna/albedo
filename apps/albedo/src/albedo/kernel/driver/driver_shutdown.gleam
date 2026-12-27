//// Kernel shutdown, exit draining, process-group supervision, reaping, and
//// job-stop coordination for `albedo/kernel/driver`.

import albedo/kernel/driver/driver_codec
import albedo/kernel/link
import albedo/kernel/process/native
import albedo/kernel/process/restart_log
import albedo/kernel/process/supervision.{
  type Proc, type Remote, type Supervised,
}
import albedo/kernel/protocol/wire
import albedo_clock
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Must exceed the kernel's own cleanup deadline.
const shutdown_grace_ms = 2000

@internal
pub type NonLocalStop {
  StopNotFound
  StopUnreachable
  StopAskKernel
}

/// Supervises a recorded kernel and its groups directly, then removes its
/// run directory.
@internal
pub fn stop_recorded(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  let #(target, groups) = supervision.owned(record.owned)
  case target {
    None -> Error("recorded kernel has no verified process identity")
    Some(target) -> {
      let targets = [
        supervision.target_spec("kernel", target),
        ..supervision.job_specs(groups)
      ]
      case
        supervision.verdict(supervision.supervise(
          remote,
          targets,
          supervision.term_ms,
          supervision.kill_ms,
        ))
      {
        Ok(Nil) -> {
          supervision.remove_run_dir(remote, record.run_dir)
          Ok(Nil)
        }
        Error(reason) -> Error(reason)
      }
    }
  }
}

/// Checked signals and process identity, with the kernel's stop authority.
@internal
pub fn cleanup_spare(fields: Dynamic) -> Result(Nil, String) {
  supervision.verdict(supervision.supervise(
    None,
    [supervision.target_spec("spare", supervision.target_of(fields))],
    supervision.term_ms,
    supervision.kill_ms,
  ))
}

@internal
pub fn stop_local_job(
  remote: Option(Remote),
  id: String,
  group: Proc,
) -> Result(Nil, String) {
  supervision.verdict(supervision.supervise(
    remote,
    [supervision.target_spec("job " <> id, group)],
    supervision.term_ms,
    supervision.kill_ms,
  ))
}

@internal
pub fn classify_stop_non_local(
  known_ids: List(String),
  id: String,
  connected: Bool,
) -> NonLocalStop {
  case list.contains(known_ids, id), connected {
    False, _ -> StopNotFound
    True, False -> StopUnreachable
    True, True -> StopAskKernel
  }
}

@internal
pub fn supervise_targets(
  remote: Option(Remote),
  target: Option(Proc),
  groups: Dict(String, Proc),
  term: Int,
  kill: Int,
) -> Supervised {
  let kernel = case target {
    None -> []
    Some(proc) -> [supervision.target_spec("kernel", proc)]
  }
  let targets = list.append(kernel, supervision.job_specs(groups))
  supervision.supervise(remote, targets, term, kill)
}

@internal
pub fn shutdown_deadline() -> Int {
  albedo_clock.monotonic_ms() + shutdown_grace_ms
}

/// The shutdown request goes out even when the link cannot record it, as
/// when the owner whose store holds the link is gone. The kernel ends either
/// way and nothing replays a frame to it afterwards; unsent, its cleanup
/// callbacks never run and the stop waits out its whole grace for an exit
/// nobody asked for.
@internal
pub fn request_shutdown(
  state: s,
  send_encoded: fn(String, s) -> Result(s, #(String, s)),
  is_greeted: fn(s) -> Bool,
  out_of: fn(s) -> Int,
  with_out: fn(s, Int) -> s,
  write_envelope: fn(s, Int, String) -> Nil,
) -> s {
  let frame = wire.encode(wire.Shutdown)
  case send_encoded(frame, state) {
    // Nothing follows a shutdown to renumber it, so it goes out now even
    // to a kernel that has not greeted.
    Ok(sent) -> {
      use <- bool.guard(when: is_greeted(sent), return: sent)
      write_envelope(sent, out_of(sent), frame)
      sent
    }
    Error(#(_, kept)) -> {
      let seq = out_of(kept) + 1
      write_envelope(kept, seq, frame)
      with_out(kept, seq)
    }
  }
}

/// Keeps accepting ownership transfers while shutdown is in flight: a job
/// may finish spawning after the shutdown request was sent.
@internal
pub fn await_exit(
  state: s,
  deadline: Int,
  jobs: Dict(String, Proc),
  groups_of: fn(s) -> Dict(String, Proc),
  select_conn: fn(process.Selector(native.Event), s) ->
    process.Selector(native.Event),
  on_exited: fn(s) -> s,
  on_data: fn(BitArray, s) -> s,
) -> #(s, Dict(String, Proc)) {
  let known = dict.merge(jobs, groups_of(state))
  let now = albedo_clock.monotonic_ms()
  use <- bool.guard(when: now >= deadline, return: #(state, known))
  let selector = process.new_selector() |> select_conn(state)
  case process.selector_receive(selector, int.min(50, deadline - now)) {
    Ok(native.Exited(_)) -> #(on_exited(state), known)
    Ok(native.Data(data)) ->
      await_exit(
        on_data(data, state),
        deadline,
        known,
        groups_of,
        select_conn,
        on_exited,
        on_data,
      )
    _ ->
      await_exit(
        state,
        deadline,
        known,
        groups_of,
        select_conn,
        on_exited,
        on_data,
      )
  }
}

/// A boot that failed before the kernel declared itself ends the bridge and
/// removes the run directory, which a kernel that did start notices and
/// leaves. One that did declare itself is supervised like any shutdown.
@internal
pub fn reap_start(
  remote: Option(Remote),
  bridge_port: Option(Port),
  target: Option(Proc),
  groups: Dict(String, Proc),
) -> #(Supervised, Result(Nil, String)) {
  // The bridge is always this machine's process, even when it is an ssh
  // client and the kernel runs elsewhere.
  let bridge = case bridge_port {
    Some(port) ->
      case native.os_pid(port) {
        Some(pid) -> [supervision.Target("bridge", Some(pid), None, None)]
        None -> []
      }
    None -> []
  }
  let local =
    supervision.verdict(supervision.supervise(
      None,
      bridge,
      supervision.term_ms,
      supervision.kill_ms,
    ))
  let supervised =
    supervise_targets(
      remote,
      target,
      groups,
      supervision.term_ms,
      supervision.kill_ms,
    )
  let owned = supervision.verdict(supervised)
  let outcome = case local {
    Ok(Nil) -> owned
    _ -> local
  }
  #(supervised, outcome)
}

/// The kernel is gone for good: its durable link and run directory go too.
@internal
pub fn reap_finish(
  remote: Option(Remote),
  run_dir: String,
  close_conn: fn() -> Nil,
  forget: fn() -> Result(Result(Nil, String), Nil),
  outcome: Result(Nil, String),
) -> Result(Nil, String) {
  close_conn()
  case outcome {
    Ok(Nil) ->
      case forget() {
        Ok(Ok(Nil)) -> {
          supervision.remove_run_dir(remote, run_dir)
          Ok(Nil)
        }
        Ok(Error(reason)) ->
          Error("kernel ownership cleanup failed: " <> reason)
        Error(Nil) -> Error("kernel ownership cleanup was not confirmed")
      }
    _ -> outcome
  }
}

@internal
pub fn lost_signaled_groups(
  groups: Dict(String, Proc),
  supervised: Supervised,
) -> Option(Dict(String, Proc)) {
  case supervised {
    supervision.Answered(verdicts) ->
      Some(
        list.filter_map(verdicts, driver_codec.signaled_job(groups, _))
        |> dict.from_list,
      )
    _ -> None
  }
}

/// One line in the daemon log for a kernel that stopped or was replaced.
/// `new` is the kernel that takes its place; None for a stop with no
/// replacement, such as a release an idle sweep made.
@internal
pub fn note_stop(
  session: String,
  kernel: String,
  opened_at: Option(Int),
  now: Int,
  new: Option(String),
  cause: restart_log.Cause,
) -> Nil {
  let uptime = option.map(opened_at, fn(opened) { now - opened })
  restart_log.log(restart_log.describe(
    session,
    Some(kernel),
    new,
    cause,
    uptime,
  ))
}

@internal
pub fn expire_stop_waiter(
  stopping: Dict(String, List(w)),
  id: String,
  tag: Reference,
  tag_of: fn(w) -> Reference,
) -> Option(#(w, Dict(String, List(w)))) {
  let waiters = dict.get(stopping, id) |> result.unwrap([])
  case list.partition(waiters, fn(waiter) { tag_of(waiter) == tag }) {
    #([waiter], remaining) -> {
      let updated = case remaining {
        [] -> dict.delete(stopping, id)
        _ -> dict.insert(stopping, id, remaining)
      }
      Some(#(waiter, updated))
    }
    _ -> None
  }
}

@internal
pub fn remove_stop_caller(
  stopping: Dict(String, List(w)),
  caller: Monitor,
  caller_of: fn(w) -> Monitor,
  timer_of: fn(w) -> Timer,
) -> Result(Dict(String, List(w)), Nil) {
  let #(updated, found) =
    dict.fold(stopping, #(dict.new(), False), fn(acc, id, waiters) {
      let #(kept, found) = acc
      let #(removed, keep) =
        list.partition(waiters, fn(waiter) { caller_of(waiter) == caller })
      list.each(removed, fn(waiter) {
        let _cancelled = process.cancel_timer(timer_of(waiter))
        Nil
      })
      let kept = case keep {
        [] -> kept
        _ -> dict.insert(kept, id, keep)
      }
      #(kept, found || removed != [])
    })
  use <- bool.guard(when: !found, return: Error(Nil))
  Ok(updated)
}

/// A failure with no caller to answer goes to the log. A clean outcome is
/// silent.
@internal
pub fn report(event: fn(String) -> log, outcome: Result(Nil, String)) -> Nil {
  case outcome {
    Ok(Nil) -> Nil
    Error(reason) -> native.log(event(reason))
  }
}

@internal
pub fn sorted_job_ids(jobs: Dict(String, Proc)) -> List(String) {
  dict.keys(jobs) |> list.sort(string.compare) |> list.take(200)
}
