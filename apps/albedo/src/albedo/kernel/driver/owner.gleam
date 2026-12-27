//// The process that owns one kernel: its connection, sequencing, job
//// ownership, liveness probes, and checked cleanup.
////
//// The kernel runs detached, in its own session, listening on a unix socket
//// in its run directory (`albedo_link.py`). A local kernel is reached
//// through a relay process (`launch.relay`) that speaks as a port would. A
//// remote kernel, or one whose socket path is too long to connect to, is
//// reached through a bridge port (`albedo_bridge.py`) that copies the same
//// 4-byte-framed messages. Either can die, here or over ssh, without the
//// kernel or its jobs noticing. Every frame after the attach handshake is
//// wrapped as `{seq, ack, frame}` (`wire.gleam`): what this side sends is
//// persisted through the session link until the kernel acknowledges it, and
//// a reattach resends the rest. A kernel frame already seen is dropped.
////
//// The kernel owns the process group of every job it starts. The driver
//// records the groups the kernel reports, so it can still end them when the
//// kernel cannot (`supervision.gleam`).
////
//// While the kernel has work, the driver probes it with `{"ping": n}`,
//// which the link's reader thread answers whenever it can take the GIL.
//// Unanswered pings are explained by the process itself to the log and to
//// a waiting model (`wedge.gleam`). What ends such a kernel is a cell's
//// deadline, which the driver keeps for backgrounded cells too, or the idle
//// limit for a kernel asleep or stopped with nothing bounding it
//// (robot-docs/kernel.md, "Unresponsive kernels").

import albedo/kernel/driver.{
  type Error, type Next, type State, Continue, Halt, State,
}
import albedo/kernel/driver/driver_codec
import albedo/kernel/driver/driver_probes
import albedo/kernel/driver/driver_shutdown
import albedo/kernel/driver/driver_startup
import albedo/kernel/driver/driver_wire
import albedo/kernel/driver/recovery_metrics
import albedo/kernel/process/native
import albedo/kernel/process/process_probe
import albedo/kernel/process/recovery
import albedo/kernel/process/restart_log
import albedo/kernel/process/supervision.{type Proc, type Supervised}
import albedo/kernel/process/wedge
import albedo/kernel/protocol/cell_status
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import albedo_process
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree

/// A kernel that ignored shutdown gets less patience.
const escalate_term_ms = 200

const escalate_kill_ms = 500

/// The bridge's exit status when no kernel is there.
const gone_status = 3

/// Give up waiting for remote job stop confirmation.
const remote_stop_timeout_ms = 15_000

/// A cell claim holds the opening of a turn, so a kernel too slow to answer
/// (native code holding its GIL) leaves the call to the stand-in instead.
const claim_timeout_ms = 1000

const reattach_max_ms = 2000

/// The largest packet the driver reads.
const max_frame = 8_388_608

/// A driver that ended in `ended`, such as `abandon`.
fn halted(_ended: Nil) -> Next {
  Halt
}

/// Owner events in the daemon log, printed as Erlang terms.
type LogEvent {
  KernelUnreachableAtAttach(kernel: String, reason: driver_startup.Trouble)
  KernelBusyAtAttach(kernel: String)
  KernelStartupFailed(kernel: String, error: Error)
  KernelRefusedAttach(reason: Dynamic)
  KernelUnreachable(kernel: String, orphan: Result(Result(Nil, String), Nil))
  BridgeFailed(reason: String)
  KernelAnsweringAgain(
    kernel: String,
    verdict: wedge.Verdict,
    detail: driver_probes.ProbeDetail,
  )
  KernelUnresponsive(
    kernel: String,
    verdict: wedge.Verdict,
    detail: driver_probes.ProbeDetail,
  )
  KernelWedged(
    kernel: String,
    why: driver_probes.Why,
    detail: driver_probes.ProbeDetail,
  )
  KernelRestart(kernel: String, cause: Cause)
  KernelLink(reason: String)
  OwnerLost(String)
  Escalated(String)
  Wedged(String)
  Restart(String)
  StartupReaped(String)
}

type Cause {
  MemoryCap
}

// ---- startup ----

/// Starts a driver for `boot` and waits until its kernel is ready, reachable
/// later, or failed.
@internal
pub fn start(boot: driver.Boot) -> Result(driver.Kernel, Error) {
  let reply = process.new_subject()
  let pid = process.spawn_unlinked(fn() { boot_driver(boot, reply) })
  let monitor = process.monitor(pid)
  let selector =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) { Error(driver.Lost) })
  let result = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  result
}

fn boot_driver(
  boot: driver.Boot,
  reply: Subject(Result(driver.Kernel, Error)),
) -> Nil {
  albedo_process.label(atom.create("albedo_kernel"), boot.kernel)
  process.trap_exits(True)
  let _monitor = process.monitor(boot.owner)
  // What the record says the kernel owned, so a kernel found dead at this
  // attach still has its groups ended.
  let #(target, groups) = supervision.owned(boot.owned)
  let state =
    State(
      ..driver.detached(boot.owner, boot.link, boot.host, boot.kernel),
      groups:,
      target:,
      python: boot.python,
      bridge: boot.bridge,
      cwd: boot.cwd,
      remote: boot.remote,
      spare: boot.spare,
      modules: boot.modules,
      run_dir: boot.run_dir,
      token: boot.token,
      session: boot.session,
      table: Some(driver.own_table()),
      grace: boot.grace,
      out: boot.out_seq,
      expected_bundle: driver_startup.expected_bundle(
        boot.remote,
        boot.fresh,
        boot.bridge,
      ),
    )
  let mode = case boot.fresh {
    True -> driver_startup.StartMode
    False -> driver_startup.AttachMode
  }
  case open_bridge(state, mode) {
    Ok(opened) ->
      driver_startup.run(
        opened,
        mode,
        driver_startup.startup_deadline(state.clock.now()),
        startup_hooks(reply),
      )
    Error(reason) -> process.send(reply, Error(driver.Unavailable(reason)))
  }
}

fn open_bridge(
  state: State,
  mode: driver_startup.Mode,
) -> Result(State, String) {
  let ack = driver.acknowledgeable(state)
  driver_startup.open_bridge(driver_startup.BridgeConfig(
    python: state.python,
    bridge: state.bridge,
    cwd: state.cwd,
    remote: state.remote,
    spare: state.spare,
    modules: state.modules,
    run_dir: state.run_dir,
    kernel: state.kernel,
    token: state.token,
    grace: state.grace,
    in_seq: ack,
    current_bundle: state.bundle,
    mode:,
    on_launch_identity: remember_launch,
  ))
  |> result.map(fn(opened) {
    State(
      ..state,
      conn: Some(driver.from_transport(opened.transport)),
      bundle: opened.bundle,
      acked: ack,
      greeted: False,
      hello_by: state.clock.now() + opened.hello_by_offset_ms,
    )
  })
}

/// The driver records a direct fork before adoption can fail. A failed
/// launch then uses the existing checked cleanup and durable reconciliation.
fn remember_launch(owner: Pid, fields: Dynamic) -> Result(Nil, Nil) {
  let monitor = process.monitor(owner)
  let reply = process.new_subject()
  process.send(driver.ticks(owner), driver.LaunchIdentity(fields, reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, fn(_) { Ok(Nil) })
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let outcome = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  outcome
}

fn startup_tick_of(tick: driver.Tick) -> driver_startup.StartupTick {
  case tick {
    driver.LaunchIdentity(fields, reply) ->
      driver_startup.TickLaunchIdentity(fields, reply)
    driver.HostReply(id, answer) -> driver_startup.TickHostReply(id, answer)
    driver.FlushAck -> driver_startup.TickFlushAck
    _ -> driver_startup.TickOther
  }
}

fn startup_hooks(
  reply: Subject(Result(driver.Kernel, Error)),
) -> driver_startup.StartupHooks(State) {
  driver_startup.StartupHooks(
    now: fn(state: State) { state.clock.now() },
    is_remote: fn(state: State) { option.is_some(state.remote) },
    is_greeted: fn(state: State) { state.greeted },
    hello_by: fn(state: State) { state.hello_by },
    cwd: fn(state: State) { state.cwd },
    stale: fn(state: State) { option.map(state.stale, driver.to_skew) },
    is_gone: fn(state: State) {
      driver_startup.gone(state.remote, state.target)
    },
    select_conn: fn(selector, state: State) {
      driver.select_conn(selector, state.conn, driver_startup.StartKernel)
    },
    select_ticks: fn(selector, wrap) {
      process.select_map(selector, driver.ticks(process.self()), fn(tick) {
        wrap(startup_tick_of(tick))
      })
    },
    on_launch_identity: fn(state: State, fields) {
      let target = supervision.target_of(fields)
      driver_wire.link_record(
        driver.link_handle(state),
        driver_codec.identity_fields(target, None),
      )
      State(..state, target: Some(target))
    },
    on_host_reply: fn(state: State, id, answer) {
      driver.host_reply(id, answer, state)
    },
    on_flush_ack: driver.flush_ack,
    on_data: startup_wire_outcome,
    on_exit_status: fn(state: State, status) {
      State(..state, conn: None, exit_status: Some(status))
    },
    on_ready: fn(state: State, frame) {
      State(..state, target: Some(supervision.target_of(frame.body)))
    },
    on_frame: fn(state: State, frame) { driver.handle_frame(frame, state) },
    on_hello: fn(state: State, greeting) { driver.hello(greeting, state) },
    on_keep_good: fn(state: State) {
      driver_startup.keep_good(
        state.remote,
        state.bridge,
        state.bundle,
        state.kernel_bundle,
      )
    },
    on_started: fn(state: State) { started(state, reply) },
    on_unreachable: fn(state: State, reason) {
      unreachable(state, reply, reason)
    },
    on_no_hello_at_attach: fn(state: State) { no_hello_at_attach(state, reply) },
    on_owner_down_attach: fn(state: State) {
      // The daemon is stopping: let the kernel be, as a detach would.
      driver.conn_close(state.conn)
      process.send(
        reply,
        Error(driver.Unavailable("kernel owner stopped during attach")),
      )
    },
    on_fail: fn(state: State, fail) {
      let error = case fail {
        driver_startup.FailLost -> driver.Lost
        driver_startup.FailUnavailable(message) -> driver.Unavailable(message)
      }
      startup_fail(state, reply, error)
    },
  )
}

fn startup_wire_outcome(
  state: State,
  data: BitArray,
) -> driver_startup.StartupDataOutcome(State) {
  case driver.read_wire(data, state) {
    driver.WFrame(frame, next) -> driver_startup.StartupFrame(frame, next)
    driver.WHello(greeting, next) -> driver_startup.StartupHello(greeting, next)
    driver.WRefused(_, next) -> driver_startup.StartupRefused(next)
    driver.WSkip(next) | driver.WPong(_, next) ->
      driver_startup.StartupSkip(next)
    driver.WInvalid -> driver_startup.StartupInvalid
  }
}

fn started(state: State, reply: Subject(Result(driver.Kernel, Error))) -> Nil {
  let state =
    driver.publish_observation(
      State(..state, opened_at: Some(state.clock.now())),
    )
  process.send(reply, Ok(process.self()))
  serve(state)
}

/// A kernel on record that did not answer this attach and was not proved
/// gone: the session gets it at once, reattaching, and the attach goes on in
/// the background.
fn unreachable(
  state: State,
  reply: Subject(Result(driver.Kernel, Error)),
  reason: driver_startup.Trouble,
) -> Nil {
  driver.conn_close(state.conn)
  native.log(KernelUnreachableAtAttach(state.kernel, reason))
  started(lost_at(reattach_later(State(..state, conn: None))), reply)
}

/// A local kernel that accepted the attach but sent no hello: one whose
/// process is gone is gone, a stopped one is unreachable, and a busy one is
/// handed to the session as is, its hello still awaited on this connection.
fn no_hello_at_attach(
  state: State,
  reply: Subject(Result(driver.Kernel, Error)),
) -> Nil {
  case recovery.no_hello(driver_startup.held_up(state.target)) {
    recovery.ConfirmLoss -> startup_fail(state, reply, driver.Lost)
    recovery.RetryConnection ->
      unreachable(state, reply, driver_startup.Stopped)
    recovery.AwaitHello -> {
      native.log(KernelBusyAtAttach(state.kernel))
      started(await_hello(State(..state, busy: True)), reply)
    }
  }
}

fn startup_fail(
  state: State,
  reply: Subject(Result(driver.Kernel, Error)),
  error: Error,
) -> Nil {
  let reported = case error {
    driver.Unavailable(message) ->
      driver.Unavailable(driver_startup.with_log_tail(
        state.remote,
        state.run_dir,
        message,
      ))
    _ -> error
  }
  native.log(KernelStartupFailed(state.kernel, reported))
  // A failed boot is a start that never served. A kernel found gone is a stop
  // of the recorded kernel instead, and `record_lost` (in `reap_start`) logs
  // that one, with the status or signal it can see.
  case error {
    driver.Lost -> Nil
    _ ->
      note_stop(
        state,
        None,
        restart_log.cause_of_death(
          state.exit_status,
          driver_codec.death_note(state.remote, state.run_dir),
        ),
      )
  }
  reap_start(State(..state, lost: error == driver.Lost))
  process.send(reply, Error(reported))
}

// ---- the loop ----

/// Runs the driver loop in the calling process. Test supports start a
/// driver this way with a hand-built state.
@internal
pub fn serve(state: State) -> Nil {
  let table = option.lazy_unwrap(state.table, driver.own_table)
  loop(State(..state, table: Some(table)))
}

fn loop(state: State) -> Nil {
  let state = arm_probe(state)
  let selector =
    process.new_selector()
    |> process.select_map(driver.requests(process.self()), driver.FromCaller)
    |> process.select_map(driver.ticks(process.self()), driver.FromTimer)
    |> driver.select_conn(state.conn, driver.FromKernel)
    |> process.select_monitors(driver.Down)
    |> process.select_other(fn(_) { driver.Ignored })
  case process.selector_receive(selector, albedo_clock.delay_ms(100)) {
    Ok(message) ->
      case step(state, message) {
        Continue(state) -> loop(state)
        Halt -> Nil
      }
    Error(Nil) -> {
      // Drop frame decoding and host-call garbage after a quiet burst.
      let _hibernated = native.hibernate()
      loop(state)
    }
  }
}

/// Handle one message, as the driver's loop does, and say what comes next.
/// The loop arms the liveness probe before it waits. Tests can deliver
/// probe ticks directly.
@internal
pub fn step(state: State, message: driver.Message) -> Next {
  let next = case message {
    driver.FromCaller(request) -> requested(request, state)
    driver.FromTimer(tick) -> ticked(tick, state)
    driver.FromKernel(event) -> kernel_event(event, state)
    driver.Down(down) -> caller_down(down, state)
    driver.Ignored -> Continue(state)
  }
  case next {
    Halt ->
      recovery_metrics.finish_reconnect(
        state.reconnect_started_us,
        recovered: False,
      )
    Continue(_) -> Nil
  }
  next
}

fn requested(request: driver.Request, state: State) -> Next {
  case request {
    driver.Execute(reply, id, data, timeout, save) ->
      execute_cell(reply, id, data, timeout, save, state)
    driver.OsPid(reply) -> {
      process.send(reply, driver.os_pid_value(state))
      Continue(state)
    }
    driver.JobCount(reply) -> {
      process.send(reply, driver.job_count_value(state))
      Continue(state)
    }
    driver.Observe(reply) -> {
      process.send(reply, driver.observation_value(state))
      Continue(state)
    }
    driver.StopJob(reply, id) -> stop_one_job(reply, id, state)
    driver.Event(reply, id, name, payload) ->
      queue_event(reply, id, name, payload, state)
    driver.OpenClaims(reply) -> {
      process.send(reply, Nil)
      Continue(State(..state, claims_by: state.clock.now() + claim_timeout_ms))
    }
    driver.Ask(reply, question, within) ->
      ask_kernel(reply, question, within, state)
    driver.ConfigureHooks(reply, names) ->
      configure_kernel_hooks(reply, names, state)
    driver.Rebind(reply, host) -> {
      process.send(reply, Nil)
      Continue(State(..state, host:))
    }
    driver.Events(reply) -> {
      process.send(reply, list.reverse(state.events))
      Continue(State(..state, events: []))
    }
    driver.GetStale(reply) -> {
      process.send(reply, state.stale)
      Continue(state)
    }
    driver.MarkStale(reply, reason) -> {
      let next = mark_driver_stale(state, reason)
      process.send(reply, Nil)
      Continue(next)
    }
    driver.StopJobs(reply) -> stop_kernel_jobs(reply, state)
    driver.Stop(reply) -> stop_kernel(reply, state)
    driver.Detach(reply) -> {
      let state = driver.abandon_probe(state)
      driver.conn_close(state.conn)
      process.send(reply, Nil)
      Halt
    }
    driver.Interrupt -> Continue(interrupt_active(state, wire.Cancelled))
  }
}

fn mark_driver_stale(state: State, reason: driver.Stale) -> State {
  use <- bool.guard(when: option.is_some(state.stale), return: state)
  driver.publish_observation(State(..state, stale: Some(reason)))
}

fn queue_event(
  reply: Subject(Result(Nil, String)),
  id: String,
  name: String,
  payload: json.Json,
  state: State,
) -> Next {
  // Unlike an ask, an event is worth persisting while the kernel is
  // unreachable: deliver() holds it until the hello, and the outbox
  // resends it after a reattach.
  case driver.send(wire.Event(id:, name:, payload:), state) {
    Ok(sent) -> {
      process.send(reply, Ok(Nil))
      Continue(sent)
    }
    Error(#(reason, kept)) -> {
      process.send(reply, Error(driver_wire.persistence_error(reason)))
      Continue(kept)
    }
  }
}

fn ask_kernel(
  reply: Subject(Result(String, String)),
  question: wire.Question,
  within: driver.Within,
  state: State,
) -> Next {
  let #(is_claims, within_ms) = case within {
    driver.Claims -> #(True, 0)
    driver.Within(ms) -> #(False, ms)
  }
  case
    driver_wire.classify_ask(
      option.is_some(state.conn),
      is_claims,
      state.claims_by,
      state.clock.now(),
      within_ms,
    )
  {
    driver_wire.AskUnreachable -> {
      process.send(reply, Error("kernel is unreachable"))
      Continue(state)
    }
    driver_wire.AskRequeue(left) -> {
      process.send(
        driver.requests(process.self()),
        driver.Ask(reply, question, driver.Within(left)),
      )
      Continue(state)
    }
    driver_wire.AskClaimExpired -> {
      process.send(reply, Error("the recovery's claim deadline passed"))
      Continue(state)
    }
    driver_wire.AskNow(timeout) -> send_ask_now(reply, question, timeout, state)
  }
}

fn send_ask_now(
  reply: Subject(Result(String, String)),
  question: wire.Question,
  timeout: Int,
  state: State,
) -> Next {
  // The caller is not monitored: a dead caller only costs a reply
  // nobody reads.
  let rid = "ask-" <> int.to_string(native.unique())
  case driver.send(wire.Ask(id: rid, question:), state) {
    Ok(sent) -> {
      let timer =
        state.clock.after(
          albedo_clock.delay_ms(timeout),
          driver.AskTimeout(rid),
        )
      Continue(
        State(
          ..sent,
          asking: dict.insert(sent.asking, rid, driver.Asker(reply, timer)),
        ),
      )
    }
    Error(#(reason, kept)) -> {
      process.send(reply, Error(driver_wire.persistence_error(reason)))
      Continue(kept)
    }
  }
}

fn configure_kernel_hooks(
  reply: Subject(Result(String, String)),
  names: Option(List(String)),
  state: State,
) -> Next {
  case state.hook_scope_epoch {
    None -> {
      // Older kernels always send every hook report.
      process.send(reply, Ok("{\"ok\":true}"))
      Continue(state)
    }
    Some(epoch) ->
      requested(
        driver.Ask(
          reply,
          wire.HookScope(epoch, names),
          driver.Within(driver.ask_timeout_ms),
        ),
        state,
      )
  }
}

fn stop_kernel_jobs(
  reply: Subject(Result(List(String), String)),
  state: State,
) -> Next {
  case shutdown_state(state, supervision.term_ms, supervision.kill_ms) {
    #(Ok(Nil), _, jobs) -> {
      process.send(reply, Ok(driver_shutdown.sorted_job_ids(jobs)))
      Halt
    }
    #(Error(reason), retained, _) -> {
      let next = driver.notice(state, retained)
      process.send(reply, Error(reason))
      Continue(next)
    }
  }
}

fn stop_kernel(reply: Subject(Result(Nil, String)), state: State) -> Next {
  case shutdown_state(state, supervision.term_ms, supervision.kill_ms) {
    #(Ok(Nil), _, _) -> {
      process.send(reply, Ok(Nil))
      Halt
    }
    #(Error(reason), retained, _) -> {
      let next = driver.notice(state, retained)
      process.send(reply, Error(reason))
      Continue(next)
    }
  }
}

fn stop_one_job(
  reply: Subject(Result(Nil, driver.StopError)),
  id: String,
  state: State,
) -> Next {
  case dict.get(state.groups, id) {
    Ok(group) -> {
      let answer = driver_shutdown.stop_local_job(state.remote, id, group)
      process.send(reply, result.map_error(answer, driver.StopFailed))
      Continue(state)
    }
    Error(Nil) -> stop_non_local_job(reply, id, state)
  }
}

fn stop_non_local_job(
  reply: Subject(Result(Nil, driver.StopError)),
  id: String,
  state: State,
) -> Next {
  let known =
    list.append(
      list.map(state.external_jobs, fn(job) { job.id }),
      list.map(driver.background_cell_items(state), fn(cell) { cell.id }),
    )
  case
    driver_shutdown.classify_stop_non_local(
      known,
      id,
      option.is_some(state.conn),
    )
  {
    driver_shutdown.StopNotFound -> {
      process.send(reply, Error(driver.JobNotFound))
      Continue(state)
    }
    driver_shutdown.StopUnreachable -> {
      process.send(reply, Error(driver.StopFailed("kernel is unreachable")))
      Continue(state)
    }
    driver_shutdown.StopAskKernel -> stop_remote_job(reply, id, state)
  }
}

fn execute_cell(
  reply: Subject(Result(String, Error)),
  id: String,
  data: String,
  timeout: Int,
  save: Option(String),
  state: State,
) -> Next {
  use <- bool.lazy_guard(when: option.is_some(state.active), return: fn() {
    process.send(reply, Error(driver.Busy))
    Continue(state)
  })
  let cell = option.map(save, fn(source) { #(id, source) })
  case driver.send_encoded(data, state, cell) {
    Ok(sent) -> {
      let tag = reference.new()
      let timer =
        state.clock.after(
          albedo_clock.delay_ms(timeout),
          driver.CellDeadline(tag),
        )
      let caller = driver_wire.monitor_subject(reply)
      let sent =
        State(
          ..sent,
          active: Some(driver.Active(reply, tag, timer, caller, id)),
        )
      Continue(driver.starting(id, data, timeout, sent))
    }
    Error(#(reason, kept)) -> {
      process.send(
        reply,
        Error(driver.Unavailable(driver_wire.persistence_error(reason))),
      )
      Continue(kept)
    }
  }
}

fn stop_remote_job(
  reply: Subject(Result(Nil, driver.StopError)),
  id: String,
  state: State,
) -> Next {
  case driver.send(wire.JobStop(id:), state) {
    Ok(sent) -> {
      let tag = reference.new()
      let timer =
        state.clock.after(
          albedo_clock.delay_ms(remote_stop_timeout_ms),
          driver.StopTimeout(id, tag),
        )
      let waiter =
        driver.StopWaiter(reply, tag, timer, driver_wire.monitor_subject(reply))
      let waiters = dict.get(sent.stopping, id) |> result.unwrap([])
      Continue(
        State(
          ..sent,
          stopping: dict.insert(sent.stopping, id, [waiter, ..waiters]),
        ),
      )
    }
    Error(#(reason, kept)) -> {
      process.send(
        reply,
        Error(driver.StopFailed(driver_wire.persistence_error(reason))),
      )
      Continue(kept)
    }
  }
}

fn ticked(tick: driver.Tick, state: State) -> Next {
  let unreachable_now = state.conn == None || state.busy
  case tick {
    driver.CellDeadline(tag) -> tick_cell_deadline(tag, unreachable_now, state)
    driver.CellKill(tag) -> tick_cell_kill(tag, unreachable_now, state)
    driver.ProbeTick -> tick_probe(state)
    driver.Backstop(id, token) -> Continue(backstop(id, token, state))
    driver.BackstopKill(id, token) -> tick_backstop_kill(id, token, state)
    driver.ReattachTimer(token) -> tick_reattach(token, state)
    driver.HelloTimeout(conn) -> tick_hello_timeout(conn, state)
    driver.FlushAck -> Continue(driver.flush_ack(state))
    driver.HostReply(id, answer) ->
      Continue(driver.host_reply(id, answer, state))
    driver.AskTimeout(rid) -> tick_ask_timeout(rid, state)
    driver.StopTimeout(id, tag) -> handle_stop_timeout(id, tag, state)
    // A launch that reports after startup has nobody to record it.
    driver.LaunchIdentity(_, _) -> Continue(state)
  }
}

fn tick_cell_deadline(
  tag: Reference,
  unreachable_now: Bool,
  state: State,
) -> Next {
  let active_tag = option.map(state.active, fn(active) { active.tag })
  case driver_probes.classify_cell_deadline(active_tag, tag, unreachable_now) {
    // Nobody can hear the cell right now. It keeps running. The
    // interrupt waits in the outbox (or the busy kernel's socket) and
    // its result is journaled when it arrives.
    driver_probes.DeadlineDetachAndInterrupt ->
      Continue(answer_detached(interrupt_active(state, wire.Deadline)))
    driver_probes.DeadlineInterrupt ->
      Continue(interrupt_active(state, wire.Deadline))
    driver_probes.DeadlineIgnore -> Continue(state)
  }
}

fn tick_cell_kill(tag: Reference, unreachable_now: Bool, state: State) -> Next {
  let active_info =
    option.map(state.active, fn(active) { #(active.tag, active.id) })
  case
    driver_probes.classify_cell_kill(
      active_info,
      tag,
      unreachable_now,
      option.is_some(state.unresponsive),
    )
  {
    driver_probes.KillDetach -> Continue(answer_detached(state))
    // The kernel could not even answer a probe: the caller is told why,
    // and what to expect, rather than that the kernel is lost.
    driver_probes.KillWedged(id) ->
      halted(wedged(driver_probes.Deadline(id), state))
    driver_probes.KillEscalate -> escalate_active_cell(state)
    driver_probes.KillIgnore -> Continue(state)
  }
}

fn escalate_active_cell(state: State) -> Next {
  case state.active {
    Some(active) -> {
      // A forced stop loses the execution. Its groups are supervised
      // before the caller is answered, so the kernel is gone by then.
      process.demonitor_process(active.caller)
      // The cell outlived its deadline and could not be interrupted: the
      // kernel goes with it, killed rather than shut down.
      note_stop(state, None, restart_log.Unresponsive)
      driver_shutdown.report(
        Escalated,
        shutdown(state, escalate_term_ms, escalate_kill_ms),
      )
      process.send(active.reply, Error(driver.Lost))
      Halt
    }
    None -> Continue(state)
  }
}

fn tick_probe(state: State) -> Next {
  let probe = driver.probe_state(State(..state, probe_armed: False))
  let ctx =
    driver_probes.ProbeContext(
      connected: option.is_some(state.conn),
      watched: driver_probes.watched(
        option.is_some(state.active),
        state.cells,
        !dict.is_empty(state.running),
        state.busy,
      ),
      remote: option.is_some(state.remote),
      unbounded: state.active == None && dict.is_empty(state.running),
      now: state.clock.now(),
      sample: fn() { sample(state) },
    )
  case driver_probes.probe_tick(probe, ctx) {
    driver_probes.ProbeReset(updated) -> {
      let next = driver.apply_probe(driver.abandon_probe(state), updated)
      Continue(driver.notice(state, next))
    }
    driver_probes.ProbeContinue(updated) ->
      Continue(driver.notice(state, driver.apply_probe(state, updated)))
    driver_probes.ProbeSend(frame, updated) -> {
      let next = driver.apply_probe(state, updated)
      metrics.count(metric.ProbeStarted)
      let started = metrics.timer()
      driver.write(next, string_tree.from_string(frame))
      Continue(driver.notice(state, State(..next, probe_started_us: started)))
    }
    driver_probes.ProbeSynthesize(verdict, first, updated) -> {
      let next =
        log_if_first_unresponsive(
          first,
          verdict,
          driver.apply_probe(state, updated),
        )
      Continue(driver.notice(state, synthesize_background(verdict, next)))
    }
    driver_probes.ProbeWedgedIdle(verdict, first, updated) -> {
      let next =
        log_if_first_unresponsive(
          first,
          verdict,
          driver.apply_probe(state, updated),
        )
      halted(wedged(driver_probes.Idle(verdict), next))
    }
  }
}

fn log_if_first_unresponsive(
  first: Bool,
  verdict: wedge.Verdict,
  state: State,
) -> State {
  use <- bool.guard(when: !first, return: state)
  native.log(KernelUnresponsive(state.kernel, verdict, probe_detail(state)))
  state
}

fn tick_backstop_kill(id: String, token: Reference, state: State) -> Next {
  let running_timer =
    dict.get(state.running, id)
    |> result.map(fn(cell) { cell.timer })
    |> option.from_result
  use <- bool.guard(
    when: !driver_probes.backstop_matches(running_timer, token),
    return: Continue(state),
  )
  halted(wedged(driver_probes.Deadline(id), state))
}

fn tick_reattach(token: Reference, state: State) -> Next {
  use <- bool.guard(
    !recovery.accepts_timer(
      recovery.ReattachTimer(state.reattach, state.conn != None),
      token,
    ),
    Continue(state),
  )
  reattach(State(..state, reattach: None))
}

fn tick_hello_timeout(conn: driver.Conn, state: State) -> Next {
  use <- bool.guard(state.conn != Some(conn) || state.greeted, Continue(state))
  no_hello(state)
}

fn tick_ask_timeout(rid: String, state: State) -> Next {
  case dict.get(state.asking, rid) {
    Error(Nil) -> Continue(state)
    Ok(asker) -> {
      process.send(asker.reply, Error("the kernel did not answer in time"))
      Continue(State(..state, asking: dict.delete(state.asking, rid)))
    }
  }
}

fn handle_stop_timeout(id: String, tag: Reference, state: State) -> Next {
  case
    driver_shutdown.expire_stop_waiter(state.stopping, id, tag, fn(w) { w.tag })
  {
    Some(#(waiter, stopping)) -> {
      process.demonitor_process(waiter.caller)
      process.send(
        waiter.reply,
        Error(driver.StopFailed(
          "Albedo could not confirm that the remote job stopped within 15 seconds. It may still be running. Check the job before starting the work again.",
        )),
      )
      Continue(State(..state, stopping:))
    }
    None -> Continue(state)
  }
}

fn kernel_event(event: native.Event, state: State) -> Next {
  case event {
    native.Data(data) -> handle_kernel_data(data, state)
    native.Eol(_) | native.NoEol(_) -> halted(abandon(state))
    native.Exited(status) ->
      bridge_lost(
        State(..state, exit_status: Some(status)),
        status == gone_status,
      )
    native.Closed | native.Other(_) -> Continue(state)
  }
}

fn handle_kernel_data(data: BitArray, state: State) -> Next {
  use <- bool.lazy_guard(
    when: bit_array.byte_size(data) > max_frame,
    return: fn() { halted(abandon(state)) },
  )
  handle_wire_data(data, state)
}

fn handle_wire_data(data: BitArray, state: State) -> Next {
  case driver.read_wire(data, state) {
    driver.WFrame(frame, next) -> handle_runtime_frame(frame, next)
    driver.WHello(greeting, next) -> handle_runtime_hello(greeting, next)
    driver.WPong(seq, next) -> Continue(probe_answered(seq, next))
    driver.WRefused(reason, next) -> {
      native.log(KernelRefusedAttach(reason))
      halted(abandon(next))
    }
    driver.WSkip(next) -> Continue(next)
    driver.WInvalid -> halted(abandon(state))
  }
}

fn handle_runtime_frame(frame: kernel_frame.Frame, next: State) -> Next {
  driver.observe_done(frame, next)
  use <- bool.lazy_guard(when: driver_codec.restarts(frame), return: fn() {
    restart(frame, next)
  })
  Continue(driver.notice(next, driver.handle_frame(frame, next)))
}

fn handle_runtime_hello(greeting: Dynamic, next: State) -> Next {
  case driver.hello(greeting, next) {
    Ok(greeted) -> Continue(driver.notice(next, finish_reconnect(greeted)))
    Error(#(reason, kept)) -> {
      native.log(KernelLink(reason))
      driver.conn_close(kept.conn)
      bridge_lost(kept, False)
    }
  }
}

fn finish_reconnect(state: State) -> State {
  // An incompatible protocol accepts a hello but discards the outbox.
  recovery_metrics.finish_reconnect(
    state.reconnect_started_us,
    recovered: state.stale != Some(driver.Protocol),
  )
  State(..state, reconnect_started_us: None)
}

fn caller_down(down: process.Down, state: State) -> Next {
  let is_active =
    option.map(state.active, fn(active) { active.caller == down.monitor })
    |> option.unwrap(False)
  use <- bool.lazy_guard(when: is_active, return: fn() {
    Continue(interrupt_active(state, wire.Cancelled))
  })
  case
    driver_shutdown.remove_stop_caller(
      state.stopping,
      down.monitor,
      fn(w) { w.caller },
      fn(w) { w.timer },
    )
  {
    Ok(stopping) -> Continue(State(..state, stopping:))
    // The owner, or anything else this driver watched: let the kernel
    // and its jobs go.
    Error(Nil) -> halted(abandon(state))
  }
}

// ---- connection loss and reattach ----

/// The connection went away. "Gone" from the bridge says the kernel is gone
/// too. Anything else is a dropped connection, and the kernel is attached
/// again.
fn bridge_lost(state: State, gone_reported: Bool) -> Next {
  metrics.count(metric.ProbeDisconnected)
  let state = driver.abandon_probe(state)
  use <- bool.lazy_guard(
    when: gone_reported && driver_startup.gone(state.remote, state.target),
    return: fn() {
      halted(
        abandon(driver.notice(
          state,
          State(..state, conn: None, exited: True, lost: True),
        )),
      )
    },
  )
  let reconnect_started_us =
    recovery_metrics.start_reconnect(state.reconnect_started_us)
  let disconnected =
    State(..state, conn: None, busy: False, reconnect_started_us:)
  let lost = lost_at(reattach_later(disconnected))
  Continue(driver.notice(state, lost))
}

/// Arms the one reattach timer. Only the message carrying the latest token
/// is acted on, so a timer armed for an earlier loss cannot spend a later
/// try.
fn reattach_later(state: State) -> State {
  let token = reference.new()
  let delay =
    recovery.backoff(driver_startup.place(state.remote), state.retries)
  let _timer =
    state.clock.after(albedo_clock.delay_ms(delay), driver.ReattachTimer(token))
  State(..state, reattach: Some(token))
}

/// Remote grace starts once. Later connection failures cannot extend it.
fn lost_at(state: State) -> State {
  State(
    ..state,
    give_up: recovery.lost_at(
      driver_startup.place(state.remote),
      state.give_up,
      state.grace,
      state.clock.now(),
    ),
  )
}

fn reattach(state: State) -> Next {
  case
    recovery.reattach(
      driver_startup.place(state.remote),
      state.retries,
      state.give_up,
      state.clock.now(),
    )
  {
    recovery.Expire -> halted(expire(state))
    recovery.Orphan -> {
      native.log(KernelUnreachable(
        state.kernel,
        driver_wire.link_orphan(driver.link_handle(state)),
      ))
      let _released = release(state)
      Halt
    }
    recovery.AttachAgain -> attach_again(state)
  }
}

/// A remote kernel unreachable for longer than its grace has exited by
/// itself and reaped its own jobs: forget it without reaching for the host.
fn expire(state: State) -> Nil {
  // A remote kernel past its grace ended on its own host; this daemon only
  // learns it is gone, and cannot say what ended it.
  note_stop(state, None, restart_log.Unknown)
  let _forgotten = driver_wire.link_forget(driver.link_handle(release(state)))
  Nil
}

/// Stops owning the kernel without touching it: a waiting cell hears it is
/// lost.
fn release(state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Error(driver.Lost))
    }
    None -> Nil
  }
  state
}

fn attach_again(state: State) -> Next {
  let tried = State(..state, retries: state.retries + 1)
  case open_bridge(state, driver_startup.AttachMode) {
    Ok(opened) ->
      Continue(driver.notice(
        state,
        await_hello(State(..opened, retries: tried.retries)),
      ))
    Error(reason) -> {
      native.log(BridgeFailed(reason))
      Continue(reattach_later(tried))
    }
  }
}

/// No hello on an open local connection. A kernel whose process is gone is
/// let go as one the bridge found gone. A stopped one counts as a failed
/// try, so its tries run out. A busy one (a long call holding the GIL, say)
/// is waited for on this connection without spending tries, since ending it
/// would lose its computation.
fn no_hello(state: State) -> Next {
  case recovery.no_hello(driver_startup.held_up(state.target)) {
    recovery.ConfirmLoss -> {
      driver.conn_close(state.conn)
      bridge_lost(state, True)
    }
    recovery.RetryConnection -> {
      driver.conn_close(state.conn)
      bridge_lost(state, False)
    }
    recovery.AwaitHello ->
      Continue(driver.notice(state, await_hello(State(..state, busy: True))))
  }
}

/// A local kernel greets at once. One that does not is looked at again
/// after the longest backoff. A remote attach waits on ssh.
fn await_hello(state: State) -> State {
  case state.remote, state.conn {
    None, Some(conn) -> {
      let _timer =
        state.clock.after(
          albedo_clock.delay_ms(reattach_max_ms),
          driver.HelloTimeout(conn),
        )
      state
    }
    _, _ -> state
  }
}

// ---- liveness and deadlines ----

fn interrupt_active(state: State, reason: wire.InterruptReason) -> State {
  case state.active {
    None -> state
    Some(active) -> {
      let _timer =
        state.clock.after(
          albedo_clock.delay_ms(2000),
          driver.CellKill(active.tag),
        )
      driver.send_best_effort(wire.Interrupt(id: active.id, reason:), state)
    }
  }
}

fn answer_detached(state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Error(driver.Detached))
      State(..state, active: None)
    }
    None -> state
  }
}

/// Acts only on the timer the cell was last backgrounded with.
fn backstop(id: String, token: Reference, state: State) -> State {
  let running_timer =
    dict.get(state.running, id)
    |> result.map(fn(cell) { cell.timer })
    |> option.from_result
  case
    driver_probes.classify_backstop(
      running_timer,
      token,
      option.is_some(state.conn),
    )
  {
    // Out of reach: the kernel keeps running it. Look again once attached.
    driver_probes.BackstopRetry(delay) -> {
      let _timer = state.clock.after(delay, driver.Backstop(id, token))
      state
    }
    driver_probes.BackstopInterrupt(delay) -> {
      let _timer = state.clock.after(delay, driver.BackstopKill(id, token))
      driver.send_best_effort(wire.Interrupt(id:, reason: wire.Deadline), state)
    }
    driver_probes.BackstopIgnore -> state
  }
}

/// One probe timer at a time, only while attached with watched work. It is
/// armed on the way into every receive, so no path has to remember it. An
/// idle attached kernel costs nothing.
fn arm_probe(state: State) -> State {
  let is_watched =
    driver_probes.watched(
      option.is_some(state.active),
      state.cells,
      !dict.is_empty(state.running),
      state.busy,
    )
  use <- bool.guard(
    when: !driver_probes.should_arm_probe(
      state.probe_armed,
      option.is_some(state.conn),
      is_watched,
    ),
    return: state,
  )
  let _timer =
    state.clock.after(driver_probes.probe_delay_ms(), driver.ProbeTick)
  State(..state, probe_armed: True)
}

/// The kernel answered: it can run Python, whatever its cell is doing.
fn probe_answered(seq: Int, state: State) -> State {
  let #(matched, previous, updated) =
    driver_probes.probe_answered(seq, driver.probe_state(state))
  use <- bool.guard(when: !matched, return: state)
  case state.probe_started_us {
    Some(_) -> {
      metrics.elapsed(metric.ProbeRoundtrip, state.probe_started_us)
      metrics.count(metric.ProbeAnswered)
    }
    None -> Nil
  }
  case previous {
    Some(verdict) ->
      native.log(KernelAnsweringAgain(
        state.kernel,
        verdict,
        probe_detail(state),
      ))
    None -> Nil
  }
  driver.apply_probe(State(..state, probe_started_us: None), updated)
}

fn synthesize_background(verdict: wedge.Verdict, state: State) -> State {
  let found =
    option.then(state.active, fn(active) {
      dict.get(state.started, active.id)
      |> option.from_result
      |> option.then(fn(entry) {
        driver_probes.synthesize_background_done(
          verdict,
          active.id,
          entry.at,
          entry.timeout,
          state.clock.now(),
          driver.probe_state(state),
        )
        |> option.map(fn(done) { #(active, entry, done) })
      })
    })
  case found {
    Some(#(active, entry, done)) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Ok(done))
      driver.backgrounded(active.id, entry, True, State(..state, active: None))
    }
    None -> state
  }
}

/// Ends a kernel past what bounded it: say so to whoever waits, journal the
/// cells backgrounded here and wake the session for them, and end it with
/// its jobs. The driver exits. The session's next open boots a fresh
/// kernel, which restores the namespace last saved to disk.
fn wedged(why: driver_probes.Why, state: State) -> Nil {
  native.log(KernelWedged(state.kernel, why, probe_detail(state)))
  note_stop(state, None, restart_log.Unresponsive)
  let note = wedged_note(why, state)
  let state = answer_wedged(note, state)
  driver.journal_wedged(note, state)
  // A shutdown frame cannot be read by it: straight to the signal ladder.
  driver.conn_close(state.conn)
  driver_shutdown.report(
    Wedged,
    shutdown(State(..state, conn: None), escalate_term_ms, escalate_kill_ms),
  )
}

/// A cell's threads kept the kernel past its memory cap after the cap
/// interrupted it (`albedo_cells.stop_threads`), and its done frame asks for
/// a new kernel. The kernel and its jobs end first and the caller hears the
/// result after, so the session's next cell finds this driver gone and
/// boots a fresh kernel.
fn restart(frame: kernel_frame.Frame, state: State) -> Next {
  let done = driver_codec.maps_without([dynamic.string("restart")], frame.body)
  case frame.id, state.active {
    Some(id), Some(active) if active.id == id -> {
      native.log(KernelRestart(state.kernel, MemoryCap))
      note_stop(state, None, restart_log.CapExceeded)
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      driver_shutdown.report(
        Restart,
        shutdown(
          State(..state, active: None),
          supervision.term_ms,
          supervision.kill_ms,
        ),
      )
      process.send(active.reply, Ok(driver_codec.encode_dynamic(done)))
      Halt
    }
    _, _ ->
      Continue(driver.notice(
        state,
        driver.handle_frame(kernel_frame.Frame(..frame, body: done), state),
      ))
  }
}

fn answer_wedged(note: String, state: State) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      let ran =
        dict.get(state.started, active.id)
        |> result.map(fn(entry) {
          driver_codec.seconds(state.clock.now() - entry.at)
        })
        |> result.unwrap(0.0)
      process.send(
        active.reply,
        Ok(driver_codec.done_json(active.id, cell_status.Interrupted, ran, note)),
      )
      State(..state, active: None)
    }
    None -> state
  }
}

fn probe_detail(state: State) -> driver_probes.ProbeDetail {
  driver_probes.probe_detail(
    driver.probe_state(state),
    state.clock.now(),
    sample(state),
    state.cells,
    dict.keys(state.running),
  )
}

fn wedged_note(why: driver_probes.Why, state: State) -> String {
  let #(running_timeout, started_timeout) = case why {
    driver_probes.Deadline(id) -> #(
      dict.get(state.running, id)
        |> result.map(fn(cell) { cell.timeout })
        |> option.from_result,
      dict.get(state.started, id)
        |> result.map(fn(entry) { entry.timeout })
        |> option.from_result,
    )
    driver_probes.Idle(_) -> #(None, None)
  }
  driver_probes.wedged_note(
    why,
    driver.probe_state(state),
    state.clock.now(),
    running_timeout,
    started_timeout,
  )
}

fn sample(state: State) -> process_probe.Sample {
  driver_probes.sample_local(state.remote, state.target, state.clock.sample)
}

// ---- shutdown ----

/// Asks the kernel to clean up, waits, then ends whatever it left behind.
/// The job groups live in their own sessions, so the kernel's death never
/// reaps them.
fn shutdown(state: State, term: Int, kill: Int) -> Result(Nil, String) {
  shutdown_state(state, term, kill).0
}

fn shutdown_state(
  state: State,
  term: Int,
  kill: Int,
) -> #(Result(Nil, String), State, Dict(String, Proc)) {
  // Shutdown drains frames but no longer handles pongs, even if it fails.
  let state = driver.abandon_probe(state)
  let asked = case state.conn {
    None -> state
    Some(_) ->
      driver_shutdown.request_shutdown(
        state,
        fn(frame, s) { driver.send_encoded(frame, s, None) },
        fn(s) { s.greeted },
        fn(s) { s.out },
        fn(s, out) { State(..s, out:) },
        fn(s, seq, frame) {
          driver.write_envelope(s, seq, driver.acknowledgeable(s), frame)
        },
      )
  }
  let jobs = asked.groups
  let #(settled, shutdown_jobs) = case asked.exited || asked.conn == None {
    True -> #(asked, jobs)
    False ->
      driver_shutdown.await_exit(
        asked,
        driver_shutdown.shutdown_deadline(),
        jobs,
        fn(s) { s.groups },
        fn(selector, s) {
          driver.select_conn(selector, s.conn, fn(event) { event })
        },
        fn(s) { State(..s, conn: None) },
        await_exit_data,
      )
  }
  // The leader exiting does not prove its group empty: plain subprocesses
  // from a cell inherit the kernel group and can outlive it.
  let supervised =
    driver_shutdown.supervise_targets(
      settled.remote,
      settled.target,
      settled.groups,
      term,
      kill,
    )
  let outcome =
    reap_finish(
      record_lost(settled, supervised),
      supervision.verdict(supervised),
    )
  #(outcome, State(..settled, conn: None, exited: True), shutdown_jobs)
}

fn await_exit_data(data: BitArray, state: State) -> State {
  case driver.read_wire(data, state) {
    driver.WFrame(frame, next) -> driver.track(frame, next)
    driver.WHello(_, next)
    | driver.WPong(_, next)
    | driver.WRefused(_, next)
    | driver.WSkip(next) -> next
    driver.WInvalid -> state
  }
}

fn abandon(state: State) -> Nil {
  // Nothing said why the kernel goes: its owner ended, its connection
  // carried garbage, or its attach was refused. `record_lost` writes the line
  // for a kernel already found gone, so only the rest is logged here.
  let _noted = case state.lost {
    True -> Nil
    False -> note_stop(state, None, restart_log.Unknown)
  }
  driver_shutdown.report(
    OwnerLost,
    shutdown(state, supervision.term_ms, supervision.kill_ms),
  )
}

fn reap_start(state: State) -> Nil {
  let bridge_port = case state.conn {
    Some(driver.Bridge(port)) -> Some(port)
    _ -> None
  }
  let #(supervised, outcome) =
    driver_shutdown.reap_start(
      state.remote,
      bridge_port,
      state.target,
      state.groups,
    )
  driver_shutdown.report(
    StartupReaped,
    reap_finish(record_lost(state, supervised), outcome),
  )
}

fn note_stop(
  state: State,
  new: Option(String),
  cause: restart_log.Cause,
) -> Nil {
  driver_shutdown.note_stop(
    state.session,
    state.kernel,
    state.opened_at,
    state.clock.now(),
    new,
    cause,
  )
}

/// A kernel found gone keeps, in the link, the jobs that ended with it. A
/// group the stop had to signal was still running when the kernel died.
/// Test supports drive this directly.
@internal
pub fn record_lost(state: State, supervised: Supervised) -> State {
  use <- bool.guard(when: !state.lost, return: state)
  let state = case
    driver_shutdown.lost_signaled_groups(state.groups, supervised)
  {
    Some(signaled) -> driver.owns(state, signaled)
    None -> state
  }
  let note = driver_codec.death_note(state.remote, state.run_dir)
  driver_wire.link_lose(driver.link_handle(state), note)
  note_stop(state, None, restart_log.cause_of_death(state.exit_status, note))
  state
}

fn reap_finish(
  state: State,
  outcome: Result(Nil, String),
) -> Result(Nil, String) {
  driver_shutdown.reap_finish(
    state.remote,
    state.run_dir,
    fn() { driver.conn_close(state.conn) },
    fn() { driver_wire.link_forget(driver.link_handle(state)) },
    outcome,
  )
}
