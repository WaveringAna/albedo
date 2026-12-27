//// Liveness probes, wedge classification, cell deadline/backstop decisions,
//// and unresponsive-kernel notifications for `albedo/kernel/driver`.

import albedo/kernel/driver/driver_codec
import albedo/kernel/process/process_probe
import albedo/kernel/process/supervision.{type Proc, type Remote}
import albedo/kernel/process/wedge
import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/wire
import albedo_clock
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

/// Between pings, and the wait for each answer.
const probe_ms = 5000

/// Unanswered pings before the process is judged.
const probe_misses_bound = 3

/// Past a backgrounded cell's deadline before the driver interrupts it.
const backstop_grace_ms = 10_000

/// Past that interrupt before the kernel is ended.
const backstop_kill_ms = 2000

const reattach_max_ms = 2000

@internal
pub type ProbeState {
  ProbeState(
    armed: Bool,
    seq: Int,
    outstanding: Option(Int),
    misses: Int,
    cpu: wedge.Window,
    unresponsive: Option(wedge.Verdict),
  )
}

@internal
pub type ProbeDetail {
  ProbeDetail(
    misses: Int,
    silent_ms: Int,
    cpu_ms: Option(Int),
    cells: Int,
    running: List(String),
  )
}

/// Why a kernel was ended past what bounded it.
@internal
pub type Why {
  Idle(wedge.Verdict)
  Deadline(String)
}

@internal
pub type ProbeContext {
  ProbeContext(
    connected: Bool,
    watched: Bool,
    remote: Bool,
    unbounded: Bool,
    now: Int,
    sample: fn() -> process_probe.Sample,
  )
}

@internal
pub type ProbeAction {
  ProbeReset(ProbeState)
  ProbeSend(frame: String, probe: ProbeState)
  ProbeContinue(ProbeState)
  ProbeSynthesize(
    verdict: wedge.Verdict,
    first_unresponsive: Bool,
    probe: ProbeState,
  )
  ProbeWedgedIdle(
    verdict: wedge.Verdict,
    first_unresponsive: Bool,
    probe: ProbeState,
  )
}

@internal
pub type DeadlineAction {
  DeadlineIgnore
  DeadlineDetachAndInterrupt
  DeadlineInterrupt
}

@internal
pub type KillAction {
  KillIgnore
  KillDetach
  KillWedged(id: String)
  KillEscalate
}

@internal
pub type BackstopAction {
  BackstopIgnore
  BackstopRetry(delay_ms: Int)
  BackstopInterrupt(delay_ms: Int)
}

@internal
pub fn probe_delay_ms() -> Int {
  albedo_clock.delay_ms(probe_ms)
}

@internal
pub fn local_pid(target: Option(Proc)) -> Option(Int) {
  case target {
    Some(supervision.Proc(pid: Some(pid), ..)) if pid > 1 -> Some(pid)
    _ -> None
  }
}

/// A local kernel's process, from /proc on Linux and ps elsewhere.
@internal
pub fn sample_local(
  remote: Option(Remote),
  target: Option(Proc),
  sampler: fn(Int) -> process_probe.Sample,
) -> process_probe.Sample {
  case remote, local_pid(target) {
    None, Some(pid) -> sampler(pid)
    _, _ -> process_probe.Unsampled
  }
}

/// Whether the kernel has work the probe should watch: a cell someone waits
/// for, cells it reported live, backgrounded cells kept to their deadline,
/// or a hello still owed since the daemon restarted.
@internal
pub fn watched(
  has_active: Bool,
  cells: Int,
  has_running: Bool,
  busy: Bool,
) -> Bool {
  has_active || cells > 0 || has_running || busy
}

@internal
pub fn should_arm_probe(
  armed: Bool,
  connected: Bool,
  is_watched: Bool,
) -> Bool {
  !armed && connected && is_watched
}

@internal
pub fn probe_reset(probe: ProbeState) -> ProbeState {
  ProbeState(..probe, outstanding: None, misses: 0, cpu: None)
}

/// A tick: with no ping out, send one. With one unanswered, count a miss
/// and, past the bound, read the process to say why.
@internal
pub fn probe_tick(probe: ProbeState, ctx: ProbeContext) -> ProbeAction {
  case ctx.connected, ctx.watched, probe.outstanding {
    False, _, _ | _, False, _ -> ProbeReset(probe_reset(probe))
    _, True, None -> {
      let seq = probe.seq + 1
      ProbeSend(
        wire.ping(seq),
        ProbeState(..probe, seq:, outstanding: Some(seq)),
      )
    }
    _, True, Some(_) -> probe_missed(probe, ctx)
  }
}

fn probe_missed(probe: ProbeState, ctx: ProbeContext) -> ProbeAction {
  let misses = probe.misses + 1
  let sample = ctx.sample()
  let first = wedge.window(probe.cpu, sample, ctx.now)
  let next = ProbeState(..probe, misses:, cpu: first)
  use <- bool.guard(
    when: misses < probe_misses_bound,
    return: ProbeContinue(next),
  )
  judged(wedge.classify(ctx.remote, sample, first, ctx.now), next, ctx)
}

fn judged(
  verdict: wedge.Verdict,
  probe: ProbeState,
  ctx: ProbeContext,
) -> ProbeAction {
  // The relay reports the closed socket in a moment.
  use <- bool.guard(when: verdict == wedge.Gone, return: ProbeContinue(probe))
  let first_unresponsive = probe.unresponsive == None
  let updated = ProbeState(..probe, unresponsive: Some(verdict))
  let silent = wedge.silent_ms(updated.cpu, ctx.now)
  case wedge.idle(verdict, ctx.unbounded, silent) {
    True -> ProbeWedgedIdle(verdict, first_unresponsive, updated)
    False -> ProbeSynthesize(verdict, first_unresponsive, updated)
  }
}

/// The kernel answered: it can run Python, whatever its cell is doing.
@internal
pub fn probe_answered(
  seq: Int,
  probe: ProbeState,
) -> #(Bool, Option(wedge.Verdict), ProbeState) {
  use <- bool.guard(when: probe.outstanding != Some(seq), return: #(
    False,
    None,
    probe,
  ))
  #(
    True,
    probe.unresponsive,
    probe_reset(ProbeState(..probe, unresponsive: None)),
  )
}

@internal
pub fn probe_detail(
  probe: ProbeState,
  now: Int,
  sample: process_probe.Sample,
  cells: Int,
  running: List(String),
) -> ProbeDetail {
  ProbeDetail(
    misses: probe.misses,
    silent_ms: wedge.silent_ms(probe.cpu, now),
    cpu_ms: wedge.cpu_used(probe.cpu, sample),
    cells:,
    running:,
  )
}

@internal
pub fn classify_cell_deadline(
  active_tag: Option(Reference),
  tag: Reference,
  unreachable_now: Bool,
) -> DeadlineAction {
  case active_tag {
    Some(current) if current == tag && unreachable_now ->
      DeadlineDetachAndInterrupt
    Some(current) if current == tag -> DeadlineInterrupt
    _ -> DeadlineIgnore
  }
}

@internal
pub fn classify_cell_kill(
  active: Option(#(Reference, String)),
  tag: Reference,
  unreachable_now: Bool,
  is_unresponsive: Bool,
) -> KillAction {
  case active {
    Some(#(current, _)) if current == tag && unreachable_now -> KillDetach
    Some(#(current, id)) if current == tag && is_unresponsive -> KillWedged(id)
    Some(#(current, _)) if current == tag -> KillEscalate
    _ -> KillIgnore
  }
}

/// Acts only on the timer the cell was last backgrounded with.
@internal
pub fn classify_backstop(
  running_timer: Option(Reference),
  token: Reference,
  connected: Bool,
) -> BackstopAction {
  case running_timer, connected {
    Some(timer), False if timer == token ->
      BackstopRetry(albedo_clock.delay_ms(reattach_max_ms))
    Some(timer), True if timer == token ->
      BackstopInterrupt(albedo_clock.delay_ms(backstop_kill_ms))
    _, _ -> BackstopIgnore
  }
}

@internal
pub fn backstop_matches(
  running_timer: Option(Reference),
  token: Reference,
) -> Bool {
  running_timer == Some(token)
}

@internal
pub fn backgrounded_due(
  at: Int,
  timeout: Int,
  now: Int,
  synthesized: Bool,
) -> Int {
  let left = int.max(0, at + timeout - now)
  case synthesized {
    True -> albedo_clock.delay_ms(left)
    False -> left + albedo_clock.delay_ms(backstop_grace_ms)
  }
}

@internal
pub fn synthesize_background_done(
  verdict: wedge.Verdict,
  id: String,
  at: Int,
  timeout: Int,
  now: Int,
  probe: ProbeState,
) -> Option(String) {
  let threshold = wedge.background_threshold_ms()
  use <- bool.guard(when: now - at < threshold, return: None)
  let note =
    wedge.unresponsive_note(
      verdict,
      id,
      timeout,
      wedge.silent_ms(probe.cpu, now),
    )
  Some(driver_codec.done_json(
    id,
    cell_status.Backgrounded,
    driver_codec.seconds(now - at),
    note,
  ))
}

@internal
pub fn wedged_note(
  why: Why,
  probe: ProbeState,
  now: Int,
  running_timeout: Option(Int),
  started_timeout: Option(Int),
) -> String {
  case why {
    Idle(verdict) -> wedge.idle_note(verdict, wedge.silent_ms(probe.cpu, now))
    Deadline(id) ->
      wedge.deadline_note(
        id,
        option.or(running_timeout, started_timeout),
        probe.unresponsive,
      )
  }
}

/// Backgrounded cells get their result in the journal and then the wake the
/// kernel would have sent, off the driver: the host may answer slowly, and
/// the kernel's end need not wait for it.
@internal
pub fn journal_wedged(
  host: fn(String, Dynamic) -> String,
  note: String,
  cells: List(driver_codec.EndedCell),
  sleep: fn(Int) -> Nil,
) -> Nil {
  use <- bool.guard(when: cells == [], return: Nil)
  process.spawn_unlinked(fn() {
    list.each(cells, fn(cell) {
      driver_codec.host_call(
        host,
        "cells.finish",
        dynamic.properties([
          #(dynamic.string("id"), dynamic.string(cell.id)),
          #(
            dynamic.string("outcome"),
            driver_codec.done_map(cell.id, cell.status, cell.ran, note),
          ),
        ]),
      )
    })
    driver_codec.announce(host, cells, sleep)
  })
  Nil
}
