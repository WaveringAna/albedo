//// One bounded maintenance worker per registry. Session owners decide releases.

import albedo/generated/sql/workspace/worktree_sql
import albedo/platform/bus/bus
import albedo/platform/host/host_memory
import albedo/workspace/worktree/artifacts
import albedo_sdk/session_info

import albedo/kernel as python
import albedo/kernel/execution/state_file
import albedo/kernel/process/reaper
import albedo/kernel/process/restart_log
import albedo/platform/host/disk
import albedo/records/attachments/media_uploads
import albedo/records/attachments/pastes
import albedo/records/history/conversation
import albedo/records/storage/active_output_store
import albedo/records/storage/images
import albedo/records/storage/sessions/state_expiry
import albedo/records/storage/transcript/replay_expiry
import albedo/records/storage/transcript/transcript_text
import albedo/runtime
import albedo/session
import albedo/session/history/session_namespace
import albedo/session/registry/session_deletion
import albedo_clock
import albedo_env/log
import albedo_file
import albedo_process/actor_call
import albedo_sdk/store
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Sweep {
  Sweep(
    home: String,
    on_deleted: fn(String) -> Nil,
    ledger: store.Store,
    host: runtime.Runtime,
    workers: List(#(String, session.Session)),
    idle_ms: Int,
    unload_ms: Int,
    budget_kb: Option(Int),
    detached_ms: Int,
    state_expiry_seconds: Int,
    image_retention_seconds: Int,
    expire_states: Bool,
    now_seconds: Int,
  )
}

pub fn run(sweep: Sweep) -> Nil {
  case
    session_deletion.discard_unused_acp(
      sweep.host,
      sweep.home,
      sweep.on_deleted,
    )
  {
    Ok(_) -> Nil
    Error(error) -> log.warning("unused ACP session cleanup failed: " <> error)
  }
  active_output_store.maintenance(sweep.home)
  // A hand edit of extensions.json reaches the deliveries it gates within
  // one sweep, even while no session is prepared and nobody reads settings.
  case runtime.reconcile_defaults(sweep.host) {
    Ok(Nil) -> Nil
    Error(reason) ->
      log.warning("extension defaults were not published: " <> reason)
  }
  let reports =
    list.filter_map(sweep.workers, fn(entry) {
      actor_call.try_call(entry.1, waiting: 5000, sending: session.Idle)
      |> result.map(fn(report) { #(entry.0, entry.1, report) })
    })
  let unowned =
    runtime.held_kernels(sweep.host)
    |> list.filter(fn(entry) { session.live(entry.0) == None })
  let #(over, usage) = release_idle(reports, unowned, sweep)
  python.reap_orphans(sweep.ledger, sweep.idle_ms)
  case conversation.activity(sweep.ledger) {
    Ok(activity) -> {
      release_unowned(unowned, activity, sweep, over, usage)
      unload_quiet(reports, activity, sweep)
    }
    Error(_) -> Nil
  }
  case sweep.expire_states {
    True -> {
      expire(reports, sweep)
      prune_pastes(sweep)
      prune_uploads(sweep)
      expire_images(sweep)
    }
    False -> Nil
  }
  expire_replays(sweep)
  let deadline = albedo_clock.monotonic_ms() + text_index_ms
  transcript_text.drain_batches(sweep.ledger, fn() {
    albedo_clock.monotonic_ms() < deadline
  })
  host_memory.collect_idle()
}

/// How long a sweep spends indexing full batches of transcript rows. A smaller
/// tail, and the backlog of a home from before the index, drain at startup.
const text_index_ms = 2000

/// How long a sweep spends dropping expired provider state. A backlog
/// continues at the next sweep, at most a minute later.
const replay_expiry_ms = 1000

/// Encrypted provider state in old transcript rows goes on its own retention.
/// The rows it rewrites wait for the text index, so this runs before the index
/// drains.
fn expire_replays(sweep: Sweep) -> Nil {
  let deadline = albedo_clock.monotonic_ms() + replay_expiry_ms
  case
    replay_expiry.expire(
      sweep.ledger,
      sweep.now_seconds * 1000,
      fn(id) { session.live(id) != None },
      fn() { albedo_clock.monotonic_ms() < deadline },
    )
  {
    Ok(0) -> Nil
    Ok(count) ->
      io.println(
        "replay expiry: stripped " <> int.to_string(count) <> " transcript rows",
      )
    Error(error) -> log.warning("replay expiry failed: " <> error)
  }
}

/// Tool-output images older than the retention go the way compaction sends
/// evicted ones; a session loaded right now keeps them until a later sweep.
fn expire_images(sweep: Sweep) -> Nil {
  let cutoff = { sweep.now_seconds - sweep.image_retention_seconds } * 1000
  case
    images.elide_older_than(sweep.ledger, cutoff, fn(id) {
      session.live(id) != None
    })
  {
    Ok(0) -> Nil
    Ok(count) ->
      io.println(
        "image expiry: elided " <> int.to_string(count) <> " tool outputs",
      )
    Error(error) -> log.warning("image expiry failed: " <> error)
  }
}

/// Saved pastes expire on the same schedule as kernel state.
fn prune_pastes(sweep: Sweep) -> Nil {
  case pastes.prune(sweep.home, sweep.state_expiry_seconds) {
    0 -> Nil
    count ->
      io.println("paste expiry: deleted " <> int.to_string(count) <> " files")
  }
}

/// unsent uploads are drafts with their own retention, not the state one.
fn prune_uploads(sweep: Sweep) -> Nil {
  case media_uploads.prune(sweep.home, albedo_clock.system_seconds()) {
    0 -> Nil
    count ->
      io.println("upload expiry: deleted " <> int.to_string(count) <> " files")
  }
}

/// Releases idle loaded kernels; answers the kilobytes the pool is still over
/// its budget and each kernel's resident set, by pid.
fn release_idle(
  reports: List(#(String, session.Session, session.Report)),
  unowned: List(#(String, runtime.Session)),
  sweep: Sweep,
) -> #(Int, List(#(Int, Int))) {
  let held = reported_kernels(reports)
  let detached =
    list.filter_map(unowned, fn(entry) {
      use pid <- result.map(runtime.kernel_pid(entry.1))
      #(pid, entry.1)
    })
  let usage =
    host_memory.rss(list.append(
      list.map(held, fn(entry) { entry.0 }),
      list.map(detached, fn(entry) { entry.0 }),
    ))
  let candidates = reaper_candidates(held, usage)
  let workers = list.map(held, fn(entry) { #(entry.0, entry.1) })
  let sessions =
    list.filter_map(reports, fn(entry) {
      option.map(entry.2.kernel, fn(pid) { #(pid, entry.0) })
      |> option.to_result(Nil)
    })
  // Kernels no actor has loaded count against the budget too.
  // `release_unowned` keeps their namespaces under the same save rules.
  let detached =
    list.map(detached, fn(entry) {
      let #(pid, kernel) = entry
      let kb = list.key_find(usage, pid) |> result.unwrap(0)
      reaper.Candidate(pid, 0, runtime.live_work(kernel) != Ok(0), 0, kb)
    })
  let all = list.append(candidates, detached)
  let total_kb = sum_kb(all)
  let idle_kb =
    all
    |> list.filter(fn(one) { !one.running && one.jobs == 0 })
    |> sum_kb
  let limits = reaper_limits(sweep, total_kb, idle_kb, list.length(all))
  // Every release asks a loaded session's actor, which writes the restart log
  // line itself; a kernel with no actor is logged here.
  let release = fn(victim, automatic) {
    release_worker_kernel(workers, victim, automatic)
  }
  let over = release_victims(candidates, limits, total_kb, release, sessions)
  evict_idle_histories(reports, sweep)
  #(over, usage)
}

fn release_worker_kernel(
  workers: List(#(Int, session.Session)),
  victim: reaper.Candidate,
  automatic: Bool,
) -> Bool {
  case list.key_find(workers, victim.pid) {
    Ok(worker) ->
      actor_call.try_call(worker, waiting: 40_000, sending: session.Release(
        _,
        automatic:,
        budget: True,
      ))
      == Ok(True)
    Error(_) -> False
  }
}

fn reported_kernels(
  reports: List(#(String, session.Session, session.Report)),
) -> List(#(Int, session.Session, session.Report)) {
  list.filter_map(reports, fn(entry) {
    case entry.2.kernel {
      Some(pid) -> Ok(#(pid, entry.1, entry.2))
      None -> Error(Nil)
    }
  })
}

fn reaper_candidates(
  held: List(#(Int, session.Session, session.Report)),
  usage: List(#(Int, Int)),
) -> List(reaper.Candidate) {
  list.map(held, fn(entry) {
    let #(pid, _, report) = entry
    reaper.Candidate(
      pid: pid,
      idle_ms: report.idle_ms,
      running: report.running,
      jobs: report.jobs,
      kilobytes: list.key_find(usage, pid) |> result.unwrap(0),
    )
  })
}

fn reaper_limits(
  sweep: Sweep,
  total_kb: Int,
  idle_kb: Int,
  count: Int,
) -> reaper.Limits {
  let budget = host_memory.refresh_kernel_budget(sweep.budget_kb, idle_kb)
  // Pressure shortens the idle grace. Only a pool still over the budget once
  // every kernel that saves whole has gone releases one at a loss.
  let pressed = budget == 0 || total_kb * 10 > budget * 9
  host_memory.set_kernel_pressure(pressed)
  case count {
    0 -> Nil
    count -> host_memory.set_kernel_average(total_kb / count)
  }
  let idle_ms = case pressed {
    True -> int.min(sweep.idle_ms, sweep.detached_ms)
    False -> sweep.idle_ms
  }
  reaper.Limits(idle_ms, budget, sweep.detached_ms)
}

fn release_victims(
  candidates: List(reaper.Candidate),
  limits: reaper.Limits,
  total_kb: Int,
  release: fn(reaper.Candidate, Bool) -> Bool,
  sessions: List(#(Int, String)),
) -> Int {
  let victims = reaper.victims(candidates, limits)
  let kept = list.filter(victims, fn(victim) { !release(victim, True) })
  let over = total_kb - sum_kb(victims) + sum_kb(kept) - limits.budget_kb
  // Kernels the budget rule did not pick go next, whole, while it is still
  // over; then the ones that cannot save whole, the longest unattended first.
  let untried =
    reaper.releasable(candidates, limits)
    |> list.filter(fn(one) { !list.contains(victims, one) })
  let #(over, refused) = relieve(untried, over, release(_, True))
  let #(over, _) =
    list.append(kept, refused)
    |> list.sort(fn(a, b) { int.compare(b.idle_ms, a.idle_ms) })
    |> relieve(over, fn(victim) {
      let released = release(victim, False)
      case released, list.key_find(sessions, victim.pid) {
        True, Ok(id) ->
          io.println(
            "kernel budget: released session "
            <> id
            <> "'s kernel with state it could not save; its next restore names what was lost",
          )
        _, _ -> Nil
      }
      released
    })
  over
}

fn evict_idle_histories(
  reports: List(#(String, session.Session, session.Report)),
  sweep: Sweep,
) -> Nil {
  list.each(reports, fn(entry) {
    let report = entry.2
    case
      report.history_loaded
      && !report.running
      && report.idle_ms >= sweep.detached_ms
    {
      True -> {
        let _evicted =
          actor_call.try_call(
            entry.1,
            waiting: 5000,
            sending: session.EvictHistory,
          )
        Nil
      }
      False -> Nil
    }
  })
}

/// Releases `order` one kernel at a time while `over` (kilobytes past the
/// budget) stays positive; answers what is still over and the kernels that
/// would not go.
fn relieve(
  order: List(reaper.Candidate),
  over: Int,
  release: fn(reaper.Candidate) -> Bool,
) -> #(Int, List(reaper.Candidate)) {
  case order {
    [victim, ..rest] if over > 0 ->
      case release(victim) {
        True -> relieve(rest, over - victim.kilobytes, release)
        False -> {
          let #(over, refused) = relieve(rest, over, release)
          #(over, [victim, ..refused])
        }
      }
    _ -> #(over, [])
  }
}

/// The kernel's instance id, as the restart log names it, from its driver's
/// last published facts: no call, so a wedged kernel cannot block the sweep.
fn instance(kernel: runtime.Session) -> Option(String) {
  python.instance(kernel.kernel)
}

fn sum_kb(candidates: List(reaper.Candidate)) -> Int {
  list.fold(candidates, 0, fn(sum, one) { sum + one.kilobytes })
}

/// Stop sessions whose last turn is older than the unload limit: their
/// provider cache has expired, so nothing is lost by loading them again. The
/// session refuses while a client watches it, work is queued, or a child it
/// waits on still runs (its cache may be kept warm meanwhile).
fn unload_quiet(
  reports: List(#(String, session.Session, session.Report)),
  activity: List(#(String, Int)),
  sweep: Sweep,
) -> Nil {
  list.each(reports, fn(entry) {
    let #(id, worker, report) = entry
    let last = list.key_find(activity, id) |> result.unwrap(0)
    case
      !report.running
      && report.jobs == 0
      && sweep.now_seconds * 1000 - last >= sweep.unload_ms
    {
      True -> {
        let _unloaded =
          actor_call.try_call(worker, waiting: 40_000, sending: session.Unload)
        Nil
      }
      False -> Nil
    }
  })
}

/// Save and stop kernels no session actor is loaded for, once their session's
/// last turn is older than the idle limit and no job or cell runs in them,
/// keeping one whose save lost retained output, as for loaded sessions, unless
/// the pool is still over the budget.
/// A restarted daemon reattaches every recorded kernel, and only actors are
/// swept above, so without this those kernels stay up for good.
fn release_unowned(
  unowned: List(#(String, runtime.Session)),
  activity: List(#(String, Int)),
  sweep: Sweep,
  over: Int,
  usage: List(#(Int, Int)),
) -> Nil {
  let pressed = host_memory.kernel_pressure()
  let idle_ms = case pressed {
    True -> int.min(sweep.idle_ms, sweep.detached_ms)
    False -> sweep.idle_ms
  }
  let idle = fn(id) {
    sweep.now_seconds
    * 1000
    - { list.key_find(activity, id) |> result.unwrap(0) }
  }
  let kilobytes = fn(kernel) {
    runtime.kernel_pid(kernel)
    |> result.try(list.key_find(usage, _))
    |> result.unwrap(0)
  }
  let #(over, kept) =
    unowned
    |> list.filter(fn(entry) {
      session.live(entry.0) == None
      && runtime.live_work(entry.1) == Ok(0)
      && idle(entry.0) >= idle_ms
    })
    |> list.sort(fn(a, b) { int.compare(idle(b.0), idle(a.0)) })
    |> list.fold(#(over, []), fn(acc, entry) {
      let #(id, kernel) = entry
      let saved = session_namespace.save_state(sweep.home, id, kernel)
      case
        session_namespace.may_release(saved, automatic: True, resting: True)
      {
        True -> {
          restart_log.log(restart_log.describe(
            id,
            instance(kernel),
            None,
            restart_log.Budget,
            None,
          ))
          runtime.forget_session(sweep.host, id)
          #(acc.0 - kilobytes(kernel), acc.1)
        }
        False -> #(acc.0, [entry, ..acc.1])
      }
    })
  // Still over the budget: the kept ones go too, the longest unattended first.
  let _remaining_over = release_unsaved_kernels(kept, over, sweep, kilobytes)
  Nil
}

fn release_unsaved_kernels(
  kept: List(#(String, runtime.Session)),
  over: Int,
  sweep: Sweep,
  kilobytes: fn(runtime.Session) -> Int,
) -> Int {
  list.reverse(kept)
  |> list.fold(over, fn(over, entry) {
    let #(id, kernel) = entry
    case over > 0 {
      True -> {
        io.println(
          "kernel budget: released session "
          <> id
          <> "'s reattached kernel with state it could not save; its next restore names what was lost",
        )
        restart_log.log(restart_log.describe(
          id,
          instance(kernel),
          None,
          restart_log.Budget,
          None,
        ))
        runtime.forget_session(sweep.host, id)
        over - kilobytes(kernel)
      }
      False -> over
    }
  })
}

fn expire(
  reports: List(#(String, session.Session, session.Report)),
  sweep: Sweep,
) -> Nil {
  case conversation.list(sweep.ledger) {
    Error(_) -> Nil
    Ok(infos) -> expire_listed(reports, sweep, infos)
  }
}

fn expire_listed(
  reports: List(#(String, session.Session, session.Report)),
  sweep: Sweep,
  infos: List(session_info.Info),
) -> Nil {
  // Missing replies do not establish that a captured owner is idle. Keep
  // its state files until a later sweep can obtain a real observation.
  let active = expiry_active(reports, sweep, _)
  let protected =
    infos
    |> list.filter(fn(info) { active(info.id) })
    |> list.map(fn(info) { info.id })
  let candidates =
    list.map(infos, fn(info) {
      state_expiry.Candidate(
        info.id,
        info.last_assistant_at,
        active(info.id),
        info.stage != session_info.Idle,
      )
    })
  // A loaded session deletes its own state, in the actor where its boots
  // start: a turn begun since these reports keeps what its kernel restores.
  let unloaded =
    state_expiry.expired(
      candidates,
      sweep.now_seconds,
      sweep.state_expiry_seconds,
    )
    |> list.filter(fn(id) {
      case session.live(id) {
        Some(owner) -> {
          let _expired = session.expire_state(owner)
          False
        }
        None -> True
      }
    })
  reclaim(
    sweep.home,
    sweep.now_seconds,
    unloaded,
    protected,
    list.map(infos, fn(info) { info.id }),
  )
}

fn expiry_active(
  reports: List(#(String, session.Session, session.Report)),
  sweep: Sweep,
  id: String,
) -> Bool {
  case list.find(reports, fn(entry) { entry.0 == id }) {
    Ok(entry) -> entry.2.kernel != None || entry.2.running
    Error(_) -> list.any(sweep.workers, fn(entry) { entry.0 == id })
  }
}

/// Delete the kernel state files `reclaim_files` selects at `now`, in system
/// seconds, and log what went.
pub fn reclaim(
  home: String,
  now: Int,
  expired: List(String),
  protected: List(String),
  known: List(String),
) -> Nil {
  let #(count, bytes) = reclaim_files(home, now, expired, protected, known)
  case count > 0 {
    True ->
      io.println(
        "python state expiry: reclaimed "
        <> int.to_string(count)
        <> " files ("
        <> int.to_string(bytes)
        <> " bytes)",
      )
    False -> Nil
  }
}

/// Delete kernel state files under `home/kernels`: those of expired sessions
/// that are not protected, and orphans that belong to no known session and
/// were last written a day ago or earlier. Each state file's saved job book
/// goes with it. Answers how many state files went and their bytes.
fn reclaim_files(
  home: String,
  now: Int,
  expired: List(String),
  protected: List(String),
  known: List(String),
) -> #(Int, Int) {
  let folder = disk.join(home, "kernels")
  let due = fn(id, modified) {
    case list.contains(expired, id) {
      True -> !list.contains(protected, id)
      False -> !list.contains(known, id) && now - modified >= 86_400
    }
  }
  list.fold(disk.list(folder), #(0, 0), fn(total, name) {
    reclaim_entry(folder, name, due, total)
  })
}

fn reclaim_entry(
  folder: String,
  name: String,
  due: fn(String, Int) -> Bool,
  total: #(Int, Int),
) -> #(Int, Int) {
  let path = disk.join(folder, name)
  case albedo_file.extension(name) {
    ".state" -> reclaim_state_file(name, path, due, total)
    ".originals" -> {
      reclaim_originals_dir(name, path, due)
      total
    }
    _ -> total
  }
}

fn reclaim_state_file(
  name: String,
  path: String,
  due: fn(String, Int) -> Bool,
  total: #(Int, Int),
) -> #(Int, Int) {
  let id = albedo_file.rootname_without(name, ".state")
  case disk.regular_file(path) {
    Ok(file) ->
      case due(id, file.modified_seconds) && disk.delete(path) {
        True -> {
          state_file.discard_sidecars(path)
          #(total.0 + 1, total.1 + file.size)
        }
        False -> total
      }
    Error(Nil) -> total
  }
}

fn reclaim_originals_dir(
  name: String,
  path: String,
  due: fn(String, Int) -> Bool,
) -> Nil {
  // A live kernel swap can archive an original before its first
  // ordinary checkpoint, leaving the session with just the archive.
  let primary = albedo_file.rootname_without(path, ".originals")
  case
    string.ends_with(name, ".state.originals"),
    disk.link_info(primary),
    disk.link_info(path)
  {
    True, Error("enoent"), Ok(disk.LinkInfo(disk.Directory, _, modified, _, _))
    -> {
      let id = albedo_file.rootname_without(name, ".state.originals")
      case due(id, modified) {
        True -> state_file.discard_sidecars(primary)
        False -> Nil
      }
    }
    _, _, _ -> Nil
  }
}

/// Called by the registry's independent cache worker, never by run.
pub fn clean_worktrees(
  host: runtime.Runtime,
  home: String,
  now: Int,
  daily: Bool,
  owner: process.Pid,
) -> Nil {
  let cutoff = now - 3600
  let ledger = runtime.ledger(host)
  let candidates = fn(target) {
    store.reading(ledger, worktree_sql.cache_candidates(
      db: _,
      target: target,
      cutoff: cutoff * 1000,
    ))
  }
  let idle = fn(id) {
    process.is_alive(owner)
    && session.live(id) == None
    && !bus.is_running(id)
    && !list.any(runtime.held_kernels(host), fn(entry) { entry.0 == id })
  }
  let outcome = {
    use rows <- result.try(candidates(""))
    case rows != [] && artifacts.automatic(home, daily) {
      False -> Ok([])
      True -> artifacts.collect(home, candidates, idle, True, cutoff)
    }
  }
  case outcome {
    Error(reason) -> log.warning("worktree cache cleanup failed: " <> reason)
    Ok(_) -> Nil
  }
}
