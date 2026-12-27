//// The kernel driver's caller API, state, observation cache and frame delivery.
//// `driver/owner` runs the process that applies these transitions.
////
//// A driver is addressed by its pid. Callers send `Request`s on the subject
//// `requests` names, and the driver's own timers and workers send `Tick`s.
//// The last observation it published is in a protected ETS table other
//// processes read without waiting for the driver.

import albedo/kernel/driver/driver_codec
import albedo/kernel/driver/driver_probes
import albedo/kernel/driver/driver_shutdown
import albedo/kernel/driver/driver_wire
import albedo/kernel/driver/recovery_metrics
import albedo/kernel/job_metrics
import albedo/kernel/link
import albedo/kernel/process/native
import albedo/kernel/process/process_probe
import albedo/kernel/process/spare.{type Spare}
import albedo/kernel/process/supervision.{type Proc, type Remote}
import albedo/kernel/process/wedge
import albedo/kernel/protocol/blobs
import albedo/kernel/protocol/cell_status.{type CellStatus}
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo/telemetry/delivery
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import albedo_process/local
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/kernel.{type Job} as sdk_kernel
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/string_tree.{type StringTree}

pub const protocol = 1

/// A kernel frame is acknowledged within this.
const ack_delay_ms = 100

/// Give up waiting for the kernel to answer a job list or read.
@internal
pub const ask_timeout_ms = 10_000

/// A kernel driver, addressed by its pid.
pub type Kernel =
  sdk_kernel.Kernel

pub type Error {
  Unavailable(String)
  Busy
  Lost
  Invalid(String)
  /// The cell outlived its deadline while the kernel was out of reach. It
  /// keeps running there, and its result is journaled when the kernel is
  /// back.
  Detached
}

/// Why a kernel should give way to a current one.
pub type Stale {
  /// It runs another python bundle than the daemon's.
  Bundle
  /// It booted with another module set than its session has now.
  Modules
  /// It speaks another session protocol. Only its frozen frames still work.
  Protocol
}

pub type Observation {
  Observation(
    instance_id: String,
    build: Option(String),
    linked: Bool,
    stale: Option(Stale),
    live_job_count: Int,
    job_ids: List(String),
    running_jobs: List(Job),
    /// Awaited remote jobs the remote plugin counted but did not list, which
    /// leaves them out of `running_jobs`.
    awaited_remote_jobs: Int,
    /// Connected after a restart, but the kernel has not said hello: it is
    /// running something that holds it (not stopped, not gone).
    busy: Bool,
  )
}

/// Everything the driver needs to start a kernel (`fresh`) or attach to the
/// one a record names.
pub type Boot {
  Boot(
    owner: Pid,
    python: String,
    bridge: String,
    cwd: String,
    host: fn(String, Dynamic) -> String,
    modules: String,
    link: link.Link,
    run_dir: String,
    kernel: String,
    token: String,
    grace: Int,
    out_seq: Int,
    owned: String,
    /// The session whose kernel this is, named in the restart log.
    session: String,
    fresh: Bool,
    remote: Option(Remote),
    spare: Option(Spare),
  )
}

// ---- state ----

/// How the driver reaches its kernel: a bridge port, or a relay process
/// that speaks as one.
pub type Conn {
  Bridge(Port)
  Relay(Pid)
}

/// The cell someone waits for.
pub type Active {
  Active(
    reply: Subject(Result(String, Error)),
    tag: Reference,
    timer: Timer,
    caller: Monitor,
    id: String,
  )
}

/// A cell the driver sent and the kernel has not answered.
pub type Started {
  Started(
    timeout: Int,
    at: Int,
    summary: String,
    durable: Bool,
    started_at: Int,
    title: String,
  )
}

/// A cell answered as backgrounded, still kept to its deadline here.
pub type Running {
  Running(
    timeout: Int,
    at: Int,
    started_at: Int,
    summary: String,
    title: String,
    durable: Bool,
    synthesized: Bool,
    timer: Reference,
  )
}

pub type StopError {
  JobNotFound
  StopFailed(String)
}

pub type StopWaiter {
  StopWaiter(
    reply: Subject(Result(Nil, StopError)),
    tag: Reference,
    timer: Timer,
    caller: Monitor,
  )
}

pub type Asker {
  Asker(reply: Subject(Result(String, String)), timer: Timer)
}

pub type BackgroundCell {
  BackgroundCell(id: String, command: String, started_at: Int)
}

/// A job the remote plugin reported. It runs over ssh, so it owns no group
/// on this machine and has no pid here.
pub type RemoteJob {
  RemoteJob(
    id: String,
    command: String,
    service: Bool,
    cell: Option(String),
    started: Int,
  )
}

/// The protected table holding the driver's last published facts.
pub type Table

/// Where the driver reads time, arms its timers, and samples its kernel's
/// process. `owner.start` and `detached` use the real clock. Tests replace
/// it to control the timing of each tick and verdict.
pub type Clock {
  Clock(
    /// Monotonic milliseconds.
    now: fn() -> Int,
    /// Wall-clock milliseconds, for start times shown to people.
    wall: fn() -> Int,
    /// Deliver a tick to this driver after exactly that many milliseconds.
    after: fn(Int, Tick) -> process.Timer,
    /// A local kernel's process, by pid.
    sample: fn(Int) -> process_probe.Sample,
  )
}

/// The clock a running daemon uses.
pub fn real_clock() -> Clock {
  Clock(
    now: albedo_clock.monotonic_ms,
    wall: albedo_clock.system_ms,
    after: fn(milliseconds, tick) {
      process.send_after(ticks(process.self()), milliseconds, tick)
    },
    sample: process_probe.sample,
  )
}

/// The sequence must remain replayable until the driver answers the call.
pub type PendingCall {
  PendingCall(seq: Int, replayable: Bool)
}

/// One driver's state. Tests build it with `detached` and drive the
/// loop with `owner.serve`.
pub type State {
  State(
    conn: Option(Conn),
    host: fn(String, Dynamic) -> String,
    link: link.Link,
    owner: Pid,
    active: Option(Active),
    events: List(String),
    groups: Dict(String, Proc),
    external: Int,
    awaited_external: Int,
    external_jobs: List(RemoteJob),
    cells: Int,
    target: Option(Proc),
    python: String,
    bridge: String,
    cwd: String,
    remote: Option(Remote),
    spare: Option(Spare),
    modules: String,
    run_dir: String,
    kernel: String,
    token: String,
    table: Option(Table),
    grace: Int,
    in_seq: Int,
    blobs: blobs.Blobs,
    acked: Int,
    kack: Int,
    kdropped: Int,
    out: Int,
    /// The first seq numbered since the kernel last greeted, if any. Those
    /// frames have not been written: the hello says what the kernel has seen,
    /// and they go out then, renumbered past it if a lagging record numbered
    /// them below.
    unsent: Option(Int),
    calls: Dict(String, PendingCall),
    failed_ack_limit: Option(Int),
    stopping: Dict(String, List(StopWaiter)),
    asking: Dict(String, Asker),
    hook_scope_epoch: Option(Int),
    /// The bundle the bridge announced, or the relay hashed.
    bundle: Option(String),
    expected_bundle: Option(String),
    /// The bundle the kernel's hello names.
    kernel_bundle: Option(String),
    retries: Int,
    reattach: Option(Reference),
    /// A runtime loss spans retries and outbox replay, not initial attachment.
    reconnect_started_us: Option(Int),
    flush_armed: Bool,
    give_up: Option(Int),
    stale: Option(Stale),
    started: Dict(String, Started),
    running: Dict(String, Running),
    background_cells: List(BackgroundCell),
    probe_armed: Bool,
    probe_seq: Int,
    probe_outstanding: Option(Int),
    /// A measured ping belongs to one connection. The liveness policy can
    /// keep its outstanding sequence across a reconnect until hello.
    probe_started_us: Option(Int),
    probe_misses: Int,
    probe_cpu: wedge.Window,
    unresponsive: Option(wedge.Verdict),
    greeted: Bool,
    hello_by: Int,
    busy: Bool,
    quiescent: Bool,
    bloated: Bool,
    exited: Bool,
    lost: Bool,
    /// The exit status the kernel's port last reported, for the restart log.
    exit_status: Option(Int),
    claims_by: Int,
    /// The session this kernel serves, for the restart log.
    session: String,
    /// When this driver last began serving the kernel, on the monotonic
    /// clock; the restart log's uptime. None before the first hello, and in a
    /// test that drives the loop itself.
    opened_at: Option(Int),
    clock: Clock,
  )
}

/// The least state a driver needs: detached from its kernel, nothing
/// running.
pub fn detached(
  owner: Pid,
  link: link.Link,
  host: fn(String, Dynamic) -> String,
  kernel: String,
) -> State {
  State(
    conn: None,
    host:,
    link:,
    owner:,
    active: None,
    events: [],
    groups: dict.new(),
    external: 0,
    awaited_external: 0,
    external_jobs: [],
    cells: 0,
    target: None,
    python: "",
    bridge: "",
    cwd: "",
    remote: None,
    spare: None,
    modules: "",
    run_dir: "",
    kernel:,
    token: "",
    table: None,
    grace: 0,
    in_seq: 0,
    blobs: blobs.new(),
    acked: 0,
    kack: 0,
    kdropped: 0,
    out: 0,
    unsent: None,
    calls: dict.new(),
    failed_ack_limit: None,
    stopping: dict.new(),
    asking: dict.new(),
    hook_scope_epoch: None,
    bundle: None,
    expected_bundle: None,
    kernel_bundle: None,
    retries: 0,
    reattach: None,
    reconnect_started_us: None,
    flush_armed: False,
    give_up: None,
    stale: None,
    started: dict.new(),
    running: dict.new(),
    background_cells: [],
    probe_armed: False,
    probe_seq: 0,
    probe_outstanding: None,
    probe_started_us: None,
    probe_misses: 0,
    probe_cpu: None,
    unresponsive: None,
    greeted: False,
    hello_by: 0,
    busy: False,
    quiescent: False,
    bloated: False,
    exited: False,
    lost: False,
    exit_status: None,
    claims_by: 0,
    session: "",
    opened_at: None,
    clock: real_clock(),
  )
}

// ---- messages ----

/// What callers ask a driver.
pub type Request {
  Execute(
    reply: Subject(Result(String, Error)),
    id: String,
    data: String,
    timeout: Int,
    save: Option(String),
  )
  OsPid(reply: Subject(Result(Int, Nil)))
  JobCount(reply: Subject(Int))
  Observe(reply: Subject(Observation))
  StopJob(reply: Subject(Result(Nil, StopError)), id: String)
  OpenClaims(reply: Subject(Nil))
  Ask(
    reply: Subject(Result(String, String)),
    question: wire.Question,
    within: Within,
  )
  ConfigureHooks(
    reply: Subject(Result(String, String)),
    names: Option(List(String)),
  )
  /// Post an unsolicited event frame. The reply says the frame was persisted
  /// and queued, not that a plugin handled it: handlers report through host
  /// calls of their own.
  Event(
    reply: Subject(Result(Nil, String)),
    id: String,
    name: String,
    payload: json.Json,
  )
  Rebind(reply: Subject(Nil), host: fn(String, Dynamic) -> String)
  Events(reply: Subject(List(String)))
  GetStale(reply: Subject(Option(Stale)))
  MarkStale(reply: Subject(Nil), reason: Stale)
  StopJobs(reply: Subject(Result(List(String), String)))
  Stop(reply: Subject(Result(Nil, String)))
  Detach(reply: Subject(Nil))
  Interrupt
}

/// How long an ask may wait: the deadline the last `open_claims` set, or a
/// budget.
pub type Within {
  Claims
  Within(Int)
}

/// What the driver's timers, workers, and launcher send it.
pub type Tick {
  CellDeadline(Reference)
  CellKill(Reference)
  ProbeTick
  Backstop(id: String, token: Reference)
  BackstopKill(id: String, token: Reference)
  ReattachTimer(Reference)
  HelloTimeout(Conn)
  FlushAck
  HostReply(id: String, reply: String)
  AskTimeout(String)
  StopTimeout(id: String, tag: Reference)
  /// A zygote fork's identity, recorded before adoption can fail.
  LaunchIdentity(fields: Dynamic, reply: Subject(Nil))
}

/// The subject callers address a driver by.
@internal
pub fn requests(kernel: Kernel) -> Subject(Request) {
  process.unsafely_create_subject(
    kernel,
    atom.to_dynamic(atom.create("albedo_kernel")),
  )
}

/// The subject the driver's own timers and workers write to.
pub fn ticks(kernel: Kernel) -> Subject(Tick) {
  process.unsafely_create_subject(
    kernel,
    atom.to_dynamic(atom.create("albedo_kernel_tick")),
  )
}

/// What reaches a driver: the input of one `owner.step`.
pub type Message {
  FromCaller(Request)
  FromTimer(Tick)
  FromKernel(native.Event)
  Down(process.Down)
  Ignored
}

/// What a driver does after one message: go on with this state, or end.
pub type Next {
  Continue(State)
  Halt
}

// ---- callers ----

fn call(
  kernel: Kernel,
  make: fn(Subject(reply)) -> Request,
) -> Result(reply, Nil) {
  let reply = process.new_subject()
  let monitor = process.monitor(kernel)
  process.send(requests(kernel), make(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let result = process.selector_receive_forever(selector)
  process.demonitor_process(monitor)
  result
}

/// `save` is the source to save the cell with the frame that executes it.
pub fn execute(
  kernel: Kernel,
  id: String,
  data: String,
  timeout: Int,
  save: Option(String),
) -> Result(String, Error) {
  call(kernel, Execute(_, id, data, timeout, save))
  |> result.unwrap(Error(Lost))
}

/// Last published live cells and jobs. Unknown never means idle.
pub fn live_work(kernel: Kernel) -> Result(Int, Nil) {
  published(kernel) |> result.try(fn(facts) { facts.live_work })
}

/// Whether the kernel holds more than its memory cap: the session recycles
/// such a kernel when it rests, even where the pool would keep it resident.
pub fn bloated(kernel: Kernel) -> Bool {
  published(kernel)
  |> result.map(fn(facts) { facts.bloated })
  |> result.unwrap(False)
}

/// Background jobs whose groups are still owned, plus running cells. Zero
/// when the kernel cannot answer.
pub fn job_count(kernel: Kernel) -> Int {
  published(kernel)
  |> result.map(fn(facts) { facts.job_count })
  |> result.lazy_unwrap(fn() { call(kernel, JobCount) |> result.unwrap(0) })
}

pub fn stop_job(kernel: Kernel, id: String) -> Result(Nil, StopError) {
  call(kernel, StopJob(_, id))
  |> result.unwrap(Error(StopFailed("lost")))
}

/// The kernel's job book as the kernel's own JSON reply.
pub fn job_list(kernel: Kernel) -> Result(String, String) {
  ask(kernel, wire.JobList, Within(ask_timeout_ms))
}

/// One page of a job's output. `offset` is None for the page that ends it.
pub fn job_read(
  kernel: Kernel,
  id: String,
  offset: Option(Int),
  limit: Int,
) -> Result(String, String) {
  ask(kernel, wire.JobRead(job: id, offset:, limit:), Within(ask_timeout_ms))
}

/// Starts the deadline every `cell_claim` until the next call shares, so one
/// recovery waits at most a second however many calls it answers.
pub fn open_claims(kernel: Kernel) -> Nil {
  let _opened = call(kernel, OpenClaims)
  Nil
}

/// A cell whose call a restart lost: the kernel's done frame for it, after
/// backgrounding it if it still runs, as the kernel's own JSON reply.
pub fn cell_claim(kernel: Kernel, id: String) -> Result(String, String) {
  ask(kernel, wire.CellClaim(cell: id), Claims)
}

/// Post an unsolicited `event` frame to the kernel, persisted in its outbox.
pub fn event(
  kernel: Kernel,
  id: String,
  name: String,
  payload: json.Json,
) -> Result(Nil, String) {
  call(kernel, Event(_, id, name, payload))
  |> result.unwrap(Error("lost"))
}

fn ask(
  kernel: Kernel,
  question: wire.Question,
  within: Within,
) -> Result(String, String) {
  call(kernel, Ask(_, question, within))
  |> result.unwrap(Error("lost"))
}

/// Drains up to 100 background completion notifications.
pub fn events(kernel: Kernel) -> List(String) {
  call(kernel, Events) |> result.unwrap([])
}

pub fn interrupt(kernel: Kernel) -> Nil {
  process.send(requests(kernel), Interrupt)
}

/// Ends the kernel and every process group it owns. An error names what
/// survived.
pub fn stop(kernel: Kernel) -> Result(Nil, String) {
  call(kernel, Stop)
  |> result.unwrap(Error("kernel lost before its processes could be supervised"))
}

/// Supervises the recorded identities directly, without attaching, staging a
/// bundle, executing a host call, or starting a replacement namespace.
pub fn stop_jobs(kernel: Kernel) -> Result(List(String), String) {
  call(kernel, StopJobs)
  |> result.unwrap(Error("lost"))
}

/// Lets go of the kernel without ending it: the connection closes, the
/// kernel keeps its namespace and jobs, and a later attach picks it up.
pub fn detach(kernel: Kernel) -> Nil {
  let _detached = call(kernel, Detach)
  Nil
}

/// Registers a closure to run when this kernel's job facts change. The
/// driver sees every job frame, so a watching client learns a job started or
/// ended without observing the kernel on a timer. The closure notifies. It
/// never reads the kernel back.
pub fn watch(kernel: Kernel, notify: fn() -> Nil) -> Nil {
  registry.register(watchers(), kernel, notify)
}

/// A kernel handle the session dropped: nothing will publish its facts again.
pub fn unwatch(kernel: Kernel) -> Nil {
  registry.forget(watchers(), kernel)
}

pub fn alive(kernel: Kernel) -> Bool {
  process.is_alive(kernel)
}

/// The kernel's instance id, read from the facts its driver last published:
/// no call, so a wedged or halted driver cannot block a caller that is only
/// naming it in the log.
pub fn instance(kernel: Kernel) -> Option(String) {
  published(kernel)
  |> result.map(fn(facts) { facts.observation.instance_id })
  |> option.from_result
}

/// Whether the kernel was told to end and can no longer serve. A stop that
/// could not confirm every process keeps its driver, owning what survived,
/// so that another stop can finish the job.
pub fn stopped(kernel: Kernel) -> Bool {
  published(kernel)
  |> result.map(fn(facts) { facts.exited })
  |> result.unwrap(False)
}

/// Why the kernel should be swapped, or None while it is current.
pub fn stale(kernel: Kernel) -> Option(Stale) {
  call(kernel, GetStale) |> result.unwrap(None)
}

/// The daemon found a reason the kernel no longer fits.
pub fn mark_stale(kernel: Kernel, reason: Stale) -> Nil {
  let _marked = call(kernel, MarkStale(_, reason))
  Nil
}

/// Last complete observation, even while the driver persists a host call.
pub fn observation(kernel: Kernel) -> Result(Observation, Nil) {
  case published(kernel) {
    Ok(facts) -> Ok(facts.observation)
    Error(Nil) -> observe_with_timeout(kernel)
  }
}

fn observe_with_timeout(kernel: Kernel) -> Result(Observation, Nil) {
  let reply = process.new_subject()
  let monitor = process.monitor(kernel)
  process.send(requests(kernel), Observe(reply))
  let selector =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
  let outcome =
    process.selector_receive(selector, 1000) |> result.unwrap(Error(Nil))
  process.demonitor_process(monitor)
  outcome
}

/// The kernel's own process id, as it declared it. A remote kernel's pid
/// means nothing to this machine.
pub fn os_pid(kernel: Kernel) -> Result(Int, Nil) {
  let found =
    published(kernel)
    |> result.map(fn(facts) { facts.os_pid })
    |> result.lazy_unwrap(fn() {
      call(kernel, OsPid) |> result.unwrap(Error(Nil))
    })
  case found {
    Ok(pid) if pid > 1 -> Ok(pid)
    _ -> Error(Nil)
  }
}

/// Set the inner-call reporting scope on the current attachment.
pub fn configure_hooks(
  kernel: Kernel,
  names: Option(List(String)),
) -> Result(Nil, Error) {
  case call(kernel, ConfigureHooks(_, names)) {
    Ok(Ok(answer)) -> {
      use <- bool.guard(
        when: driver_codec.configure_hooks_ok(answer),
        return: Ok(Nil),
      )
      Error(Unavailable("kernel hook scope changed during attachment"))
    }
    Ok(Error(reason)) -> Error(Unavailable(reason))
    Error(Nil) -> Error(Lost)
  }
}

/// Swaps the live host RPC closure. A host call already in flight finishes
/// on the closure it captured.
pub fn rebind(
  kernel: Kernel,
  host: fn(String, Dynamic) -> String,
) -> Result(Nil, Error) {
  call(kernel, Rebind(_, host)) |> result.replace_error(Lost)
}

/// Supervises a recorded kernel and its groups directly, then removes its
/// run directory.
pub fn stop_recorded(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  driver_shutdown.stop_recorded(record, remote)
}

pub fn start_spare(owner: Pid, modules: List(String)) -> Result(Spare, Error) {
  spare.start(owner, modules, driver_shutdown.cleanup_spare)
  |> result.map_error(Unavailable)
}

pub fn stop_spare(spare: Spare) -> Result(Nil, String) {
  spare.stop(spare)
}

pub fn spare_current(spare: Spare) -> Bool {
  spare.current(spare)
}

// ---- published facts ----

type Published {
  Published(
    observation: Observation,
    os_pid: Result(Int, Nil),
    job_count: Int,
    live_work: Result(Int, Nil),
    bloated: Bool,
    exited: Bool,
  )
}

type Key {
  Facts
}

type TableKey {
  ObservationTable
}

fn table_key() -> local.Key(TableKey, Table) {
  local.key("albedo/kernel/driver", ObservationTable)
}

/// The driver's last published facts, read from its table without asking it.
fn published(kernel: Kernel) -> Result(Published, Nil) {
  case local.peek(kernel, table_key()) {
    Some(table) ->
      case albedo_protect.attempt(fn() { ets_lookup(table, Facts) }) {
        Ok([#(_, facts)]) -> Ok(facts)
        _ -> Error(Nil)
      }
    None -> Error(Nil)
  }
}

@internal
pub fn publish_observation(state: State) -> State {
  case state.table {
    None -> Nil
    Some(table) -> {
      let count = job_count_value(state)
      let _inserted =
        ets_insert(table, #(
          Facts,
          Published(
            observation: observation_value(state),
            os_pid: os_pid_value(state),
            job_count: count,
            live_work: case state.quiescent {
              True -> Ok(count)
              False -> Error(Nil)
            },
            bloated: state.bloated,
            exited: state.exited,
          ),
        ))
      Nil
    }
  }
  state
}

/// Creates the driver's table, which other processes find through its
/// process dictionary.
@internal
pub fn own_table() -> Table {
  let table =
    ets_new(atom.create("albedo_kernel_observation_cache"), [
      atom.create("set"),
      atom.create("protected"),
    ])
  local.put(table_key(), table)
  table
}

@internal
pub fn os_pid_value(state: State) -> Result(Int, Nil) {
  case state.remote, state.target {
    None, Some(supervision.Proc(pid: Some(pid), ..)) -> Ok(pid)
    _, _ -> Error(Nil)
  }
}

@internal
pub fn job_count_value(state: State) -> Int {
  dict.size(state.groups) + state.external + state.cells
}

@internal
pub fn background_cell_items(
  state: State,
) -> List(driver_codec.BackgroundCellItem) {
  let from_kernel =
    list.map(state.background_cells, fn(cell) {
      driver_codec.BackgroundCellItem(cell.id, cell.command, cell.started_at)
    })
  let running =
    dict.to_list(state.running)
    |> list.map(fn(entry) {
      driver_codec.RunningCellSummary(
        entry.0,
        entry.1.title,
        entry.1.started_at,
      )
    })
  driver_codec.background_cells(from_kernel, running)
}

fn remote_job_items(jobs: List(RemoteJob)) -> List(driver_codec.RemoteJobItem) {
  list.map(jobs, fn(job) {
    driver_codec.RemoteJobItem(
      job.id,
      job.command,
      job.service,
      job.cell,
      job.started,
    )
  })
}

@internal
pub fn observation_value(state: State) -> Observation {
  let summary =
    driver_codec.observation_summary(
      state.groups,
      state.external,
      state.awaited_external,
      remote_job_items(state.external_jobs),
      background_cell_items(state),
    )
  Observation(
    instance_id: state.kernel,
    build: state.kernel_bundle,
    linked: option.is_some(state.conn) && state.greeted && !state.busy,
    stale: state.stale,
    live_job_count: summary.live_job_count,
    job_ids: summary.job_ids,
    running_jobs: summary.running_jobs,
    awaited_remote_jobs: summary.awaited_remote_jobs,
    busy: state.busy,
  )
}

/// A watching session publishes the kernel's facts, so it is told here
/// rather than observing on a timer. Comparing the facts keeps a frame that
/// changed nothing about them from waking it.
@internal
pub fn notice(before: State, after: State) -> State {
  use <- bool.guard(when: facts(before) == facts(after), return: after)
  let published = publish_observation(after)
  registry.call(watchers(), process.self(), missing: Nil, crashed: Nil)
  published
}

fn facts(state: State) -> Dynamic {
  driver_codec.to_dynamic(#(
    #(option.is_some(state.conn), state.greeted),
    state.kernel_bundle,
    state.stale,
    state.groups,
    #(state.external, state.awaited_external, state.external_jobs, state.cells),
    state.background_cells,
    dict.keys(state.running) |> list.sort(string.compare),
    #(state.quiescent, state.bloated, state.target, state.busy, state.exited),
  ))
}

@internal
pub fn select_conn(
  selector: process.Selector(message),
  conn: Option(Conn),
  mapping: fn(native.Event) -> message,
) -> process.Selector(message) {
  driver_wire.select_transport(
    selector,
    option.map(conn, to_transport),
    mapping,
  )
}

// ---- the wire ----

type DeliveryLog {
  KernelSkew(kernel: String, found: Stale, protocol: Dynamic, bundle: Dynamic)
  JobCleanupFailed(id: String, cleanup: Dynamic)
  KernelCleanupFailed(failures: Dynamic)
}

@internal
pub type Inbound {
  WFrame(kernel_frame.Frame, State)
  WHello(Dynamic, State)
  WPong(Int, State)
  WRefused(Dynamic, State)
  WSkip(State)
  WInvalid
}

@internal
pub fn read_wire(data: BitArray, state: State) -> Inbound {
  let input =
    driver_wire.WireInput(
      in_seq: state.in_seq,
      kack: state.kack,
      blobs: state.blobs,
      read_media: state.link.read_media,
    )
  case driver_wire.read_wire(data, input) {
    driver_wire.WFrame(frame, in_seq, kack, held) ->
      WFrame(frame, schedule_ack(State(..state, in_seq:, kack:, blobs: held)))
    driver_wire.WHello(greeting) -> WHello(greeting, state)
    driver_wire.WPong(seq) -> WPong(seq, state)
    driver_wire.WRefused(reason) -> WRefused(reason, state)
    driver_wire.WBridgeBundle(bundle) -> WSkip(State(..state, bundle:))
    driver_wire.WSkip(in_seq, kack, held, needs_ack) ->
      WSkip(maybe_schedule_ack(
        needs_ack,
        State(..state, in_seq:, kack:, blobs: held),
      ))
    driver_wire.WInvalid -> WInvalid
  }
}

fn maybe_schedule_ack(needs_ack: Bool, state: State) -> State {
  use <- bool.guard(when: !needs_ack, return: state)
  schedule_ack(state)
}

fn schedule_ack(state: State) -> State {
  use <- bool.guard(when: state.flush_armed, return: state)
  let _timer = state.clock.after(albedo_clock.delay_ms(ack_delay_ms), FlushAck)
  State(..state, flush_armed: True)
}

/// Reading a frame prevents duplicate delivery on this driver. Acknowledging
/// it also lets the kernel discard it across daemon restarts. A later frame
/// must never acknowledge past an unanswered call.
@internal
pub fn acknowledgeable(state: State) -> Int {
  let limit = option.unwrap(state.failed_ack_limit, state.in_seq)
  dict.fold(state.calls, limit, fn(ack, _, call) {
    int.min(ack, int.max(0, call.seq - 1))
  })
}

@internal
pub fn flush_ack(state: State) -> State {
  let ack = acknowledgeable(state)
  use <- bool.guard(
    when: ack <= state.acked,
    return: State(..state, flush_armed: False),
  )
  write(state, string_tree.from_string(wire.ack_frame(ack)))
  State(..state, acked: ack, flush_armed: False)
}

/// A (re)attach answered: drop what the kernel already has, resend the
/// rest, and take its word for its identity and the jobs it still owns.
@internal
pub fn hello(
  greeting: Dynamic,
  state: State,
) -> Result(State, #(String, State)) {
  let kack = driver_wire.acknowledged(wire.ack_of(greeting), state.kack)
  let acked = skew(greeting, State(..state, kack:))
  let protocol_stale = acked.stale == Some(Protocol)
  // A record an older daemon wrote did not count replies to replayable
  // calls, so its last seq can lag what the kernel has seen. Numbering on
  // from it would make the kernel drop the next frames as repeats, both
  // those numbered from it before this hello and those after.
  use new_out <- result.try(
    driver_wire.renumber_unsent(
      protocol_stale,
      acked.unsent,
      acked.kack,
      acked.out,
      link_handle(acked),
    )
    |> result.map_error(fn(reason) { #(reason, State(..state, greeted: False)) }),
  )
  let state =
    State(
      ..acked,
      out: int.max(new_out, acked.kack),
      unsent: None,
      greeted: False,
    )
  use _ <- result.try(
    driver_wire.replay_outbox(
      protocol_stale,
      state.out,
      state.kack,
      link_handle(state),
      fn(seq, frame) {
        write_envelope(state, seq, acknowledgeable(state), frame)
      },
    )
    |> result.map_error(fn(reason) { #(reason, state) }),
  )
  // A kernel that greets can run Python: a probe it owed is forgiven.
  let state = abandon_probe(state)
  let state =
    apply_probe(
      State(
        ..state,
        retries: 0,
        give_up: None,
        greeted: True,
        busy: False,
        kernel_bundle: driver_codec.field_string(greeting, "bundle"),
      ),
      driver_probes.probe_reset(probe_state(state)),
    )
  Ok(apply_hello_facts(driver_wire.parse_hello_facts(greeting), state))
}

fn apply_hello_facts(facts: driver_wire.HelloFacts, state: State) -> State {
  driver_wire.link_record(
    link_handle(state),
    driver_codec.identity_fields(facts.target, Some(facts.epoch)),
  )
  let tracked =
    list.fold(
      facts.jobs,
      State(
        ..state,
        target: Some(facts.target),
        hook_scope_epoch: facts.hook_scope_epoch,
        quiescent: facts.quiescent,
        bloated: facts.bloated,
      ),
      fn(acc, job) { track(job, acc) },
    )
  let background =
    list.map(facts.background_cells, fn(cell) {
      BackgroundCell(cell.id, cell.command, cell.started_at)
    })
  case facts.external_update {
    Some(#(external, awaited, items)) ->
      State(
        ..tracked,
        external:,
        awaited_external: awaited,
        external_jobs: list.map(items, from_remote_job_item),
        cells: facts.cells,
        background_cells: background,
      )
    None -> State(..tracked, cells: facts.cells, background_cells: background)
  }
}

fn from_remote_job_item(job: driver_codec.RemoteJobItem) -> RemoteJob {
  RemoteJob(job.id, job.command, job.service, job.cell, job.started)
}

@internal
pub fn to_skew(stale: Stale) -> driver_wire.Skew {
  case stale {
    Bundle -> driver_wire.SkewBundle
    Modules -> driver_wire.SkewModules
    Protocol -> driver_wire.SkewProtocol
  }
}

fn from_skew(skew: driver_wire.Skew) -> Stale {
  case skew {
    driver_wire.SkewBundle -> Bundle
    driver_wire.SkewModules -> Modules
    driver_wire.SkewProtocol -> Protocol
  }
}

/// A kernel speaking another protocol, or running another bundle than the
/// bridge that reached it, is stale: the session swaps it at its next idle
/// moment. A protocol difference outranks a bundle one.
/// What a kernel's hello says it is out of step with: the protocol it
/// declares, or none, and the bundle it runs against the one expected. The
/// protocol is checked first, since a kernel on another protocol cannot be
/// trusted to name its bundle.
pub fn skew_of(
  declared_protocol: Result(Int, a),
  bundle: Option(String),
  expected: Option(String),
) -> Option(Stale) {
  driver_wire.skew_of(protocol, declared_protocol, bundle, expected)
  |> option.map(from_skew)
}

/// A kernel found stale for `found` after `previous`: another protocol is
/// never forgotten, since only its frozen frames work.
pub fn restale(previous: Option(Stale), found: Stale) -> Stale {
  driver_wire.restale(option.map(previous, to_skew), to_skew(found))
  |> from_skew
}

fn skew(greeting: Dynamic, state: State) -> State {
  let stale =
    driver_wire.check_skew(
      protocol,
      greeting,
      state.expected_bundle,
      state.bundle,
      option.map(state.stale, to_skew),
      fn(found, proto, bundle) {
        native.log(KernelSkew(state.kernel, from_skew(found), proto, bundle))
      },
    )
    |> option.map(from_skew)
  State(..state, stale:)
}

// ---- kernel frames ----

/// One kernel frame. Test supports drive this directly.
pub fn handle_frame(received: kernel_frame.Frame, state: State) -> State {
  let frame = received.body
  case received.kind, received.id {
    kernel_frame.Done(status), Some(id) ->
      handle_done_frame(received, id, status, frame, state)
    kernel_frame.JobStop, Some(id) -> handle_job_stop_frame(id, frame, state)
    kernel_frame.Answer(ask), Some(rid) ->
      handle_answer_frame(ask, rid, frame, state)
    kernel_frame.Call, Some(id) -> receive_host_call(id, frame, state)
    kernel_frame.Job, _ -> journal(frame, track(received, state))
    kernel_frame.Cells, _ -> handle_cells_frame(received, frame, state)
    kernel_frame.Jobs, _ -> receive_job_counts(received, state)
    kernel_frame.Trace, _ -> {
      delivery.remember(state.session, frame)
      journal(frame, state)
    }
    _, _ -> track(received, state)
  }
}

fn handle_done_frame(
  received: kernel_frame.Frame,
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  let active_id = option.map(state.active, fn(active) { active.id })
  case driver_codec.classify_done(active_id, id) {
    driver_codec.MatchActive -> answer_active_done(id, status, frame, state)
    driver_codec.DetachedDone -> journal_detached_done(id, status, frame, state)
    driver_codec.OtherDone -> track(received, state)
  }
}

fn answer_active_done(
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  case state.active {
    Some(active) -> {
      let _cancelled = process.cancel_timer(active.timer)
      process.demonitor_process(active.caller)
      process.send(active.reply, Ok(driver_codec.encode_dynamic(frame)))
      ended(id, status, State(..state, active: None))
    }
    None -> state
  }
}

fn journal_detached_done(
  id: String,
  status: Option(CellStatus),
  frame: Dynamic,
  state: State,
) -> State {
  let synthesized_summary = case dict.get(state.running, id) {
    Ok(Running(synthesized: True, summary:, ..)) -> Some(summary)
    _ -> None
  }
  driver_codec.journal_detached_done(
    state.host,
    id,
    status,
    frame,
    synthesized_summary,
    process.sleep,
  )
  ended(id, status, state)
}

fn handle_cells_frame(
  received: kernel_frame.Frame,
  frame: Dynamic,
  state: State,
) -> State {
  case driver_codec.decode_cells_frame(frame) {
    Some(update) -> {
      // No live cell means every backgrounded one ended, however it
      // reported it.
      let running = case update.reset {
        True -> dict.new()
        False -> state.running
      }
      let background =
        list.map(update.background, fn(cell) {
          BackgroundCell(cell.id, cell.command, cell.started_at)
        })
      State(
        ..state,
        cells: update.live,
        running:,
        background_cells: background,
        quiescent: update.quiescent,
        bloated: update.bloated,
      )
    }
    None -> track(received, state)
  }
}

@internal
pub fn observe_done(frame: kernel_frame.Frame, state: State) -> Nil {
  use id, outcome <- recovery_metrics.observe_done(frame, state.clock.now)
  case dict.get(state.started, id), dict.get(state.running, id) {
    Ok(Started(at:, ..)), _ -> Some(#(metric.CellTerminalDirect(outcome), at))
    _, Ok(Running(at:, ..)) -> Some(#(metric.CellTerminalLate(outcome), at))
    _, _ -> None
  }
}

fn finish_elapsed(
  id: String,
  frame: Dynamic,
  state: State,
) -> Option(#(metric.TerminalResult, Int)) {
  use <- recovery_metrics.finish_elapsed(id, frame, state.clock.now)
  case dict.get(state.running, id) {
    Ok(Running(durable: True, at:, ..)) -> Some(at)
    _ -> None
  }
}

fn receive_host_call(id: String, frame: Dynamic, state: State) -> State {
  let #(state, elapsed) = case driver_codec.finished_call_id(frame) {
    Some(finished) -> #(
      State(..state, running: dict.delete(state.running, finished)),
      finish_elapsed(finished, frame, state),
    )
    None -> #(state, None)
  }
  case
    driver_wire.classify_host_call(
      dict.has_key(state.calls, id),
      id,
      frame,
      link_handle(state),
    )
  {
    driver_wire.IgnoreHostCall -> state
    driver_wire.RunHostCall(method, args, replayable) -> {
      let parent = ticks(process.self())
      let host = state.host
      // Work requests never block interrupt or timeout handling.
      process.spawn_unlinked(fn() {
        let answer = driver_codec.host_call(host, method, args)
        recovery_metrics.observe_finish(elapsed, answer)
        process.send(parent, HostReply(id, answer))
      })
      let call = PendingCall(state.in_seq, replayable)
      State(..state, calls: dict.insert(state.calls, id, call))
    }
    driver_wire.FailHostCall(code, message) ->
      host_reply(id, wire.failed_reply(code, message), state)
  }
}

fn receive_job_counts(received: kernel_frame.Frame, state: State) -> State {
  case driver_codec.decode_job_counts(received.body) {
    driver_codec.JobCounts(external, awaited, items) ->
      State(
        ..state,
        external:,
        awaited_external: awaited,
        external_jobs: list.map(items, from_remote_job_item),
      )
    driver_codec.ExternalOnly(external) -> State(..state, external:)
    driver_codec.IgnoreJobCounts -> track(received, state)
  }
}

/// Answers a host call through the outbox. Test supports drive this
/// directly.
pub fn host_reply(id: String, reply: String, state: State) -> State {
  let call = dict.get(state.calls, id) |> option.from_result
  let replayable = option.map(call, fn(pending) { pending.replayable })
  let state = State(..state, calls: dict.delete(state.calls, id))
  case
    driver_wire.persist_host_reply(
      link_handle(state),
      state.out,
      replayable,
      state.greeted,
      id,
      reply,
    )
  {
    Ok(#(seq, frame)) -> {
      // The reply and the acknowledgment that releases it travel together.
      let state = deliver(state, seq, frame)
      State(..state, out: seq, kdropped: state.kack)
    }
    Error(_) -> {
      // Without a saved reply, a restarted daemon needs the original call.
      let seq =
        option.map(call, fn(pending) { pending.seq })
        |> option.unwrap(state.in_seq)
      let limit =
        int.min(option.unwrap(state.failed_ack_limit, seq), int.max(0, seq - 1))
      State(..state, failed_ack_limit: Some(limit))
    }
  }
}

/// Job ownership bookkeeping shared by the loop and the startup and shutdown
/// drains: a started job's group is recorded, and a job proven gone releases
/// its group.
@internal
pub fn track(received: kernel_frame.Frame, state: State) -> State {
  case driver_codec.decode_track(received, state.clock.wall()) {
    driver_codec.AddGroup(id, group) ->
      owns(state, dict.insert(state.groups, id, group))
    driver_codec.RemoveGroup(id) -> {
      let groups = dict.delete(state.groups, id)
      job_metrics.removed(state.groups, groups, received.body)
      owns(state, groups)
    }
    driver_codec.LogJobCleanupFailed(id, cleanup) -> {
      metrics.count(metric.JobCleanupFailed)
      native.log(JobCleanupFailed(id, cleanup))
      state
    }
    driver_codec.LogKernelCleanupFailed(failures) -> {
      native.log(KernelCleanupFailed(failures))
      state
    }
    driver_codec.NoTrack -> state
  }
}

fn handle_job_stop_frame(id: String, frame: Dynamic, state: State) -> State {
  case dict.get(state.stopping, id) {
    Error(Nil) -> state
    Ok(waiters) -> {
      let answer = case driver_codec.decode_job_stop_answer(frame) {
        driver_codec.JobStopped -> Ok(Nil)
        driver_codec.JobNotFoundAnswer -> Error(JobNotFound)
        driver_codec.JobStopFailed(reason) -> Error(StopFailed(reason))
      }
      list.each(waiters, fn(waiter) {
        let _cancelled = process.cancel_timer(waiter.timer)
        process.demonitor_process(waiter.caller)
        process.send(waiter.reply, answer)
      })
      State(..state, stopping: dict.delete(state.stopping, id))
    }
  }
}

fn handle_answer_frame(
  ask: kernel_frame.AskKind,
  rid: String,
  frame: Dynamic,
  state: State,
) -> State {
  case dict.get(state.asking, rid) {
    // Answered after its deadline. The turn took the stand-in, so a
    // result the claim carries goes to the journal, as an unclaimed
    // done would.
    Error(Nil) -> {
      driver_codec.record_late_claim(state.host, ask, frame)
      state
    }
    Ok(asker) -> {
      let _cancelled = process.cancel_timer(asker.timer)
      let answer =
        driver_codec.maps_without(
          [dynamic.string("type"), dynamic.string("id")],
          frame,
        )
      process.send(asker.reply, Ok(driver_codec.encode_dynamic(answer)))
      State(..state, asking: dict.delete(state.asking, rid))
    }
  }
}

/// The groups are recorded as they change, so a daemon that finds the
/// kernel dead after a restart can still end them.
@internal
pub fn owns(state: State, groups: Dict(String, Proc)) -> State {
  use <- bool.guard(when: groups == state.groups, return: state)
  driver_wire.link_own(link_handle(state), supervision.groups_json(groups))
  State(..state, groups:)
}

/// The newest 100 job and trace frames, what `events` hands out.
fn journal(frame: Dynamic, state: State) -> State {
  State(..state, events: driver_codec.journal_frame(state.events, frame))
}

// ---- outbox ----

/// Sequences, persists, and (when attached) writes one frame.
@internal
pub fn send(
  message: wire.Outgoing,
  state: State,
) -> Result(State, #(String, State)) {
  send_encoded(wire.encode(message), state, None)
}

@internal
pub fn send_encoded(
  frame: String,
  state: State,
  cell: Option(#(String, String)),
) -> Result(State, #(String, State)) {
  let seq = state.out + 1
  case driver_wire.link_persist(link_handle(state), seq, frame, cell) {
    Ok(Nil) -> {
      let state = deliver(state, seq, frame)
      Ok(State(..state, out: seq, kdropped: state.kack))
    }
    Error(reason) -> Error(#(reason, state))
  }
}

/// Writes a numbered frame to a greeted kernel. Until the kernel greets,
/// the frame waits for the hello, which sends every frame the kernel has
/// not seen: written now, under a seq a lagging record gave it, the kernel
/// could drop it, or take it and then take it again renumbered.
fn deliver(state: State, seq: Int, frame: String) -> State {
  let #(write_now, unsent) =
    driver_wire.deliver_decision(state.greeted, state.unsent, seq)
  use <- bool.guard(when: !write_now, return: State(..state, unsent:))
  let ack = acknowledgeable(state)
  write_envelope(state, seq, ack, frame)
  State(..state, acked: ack)
}

@internal
pub fn send_best_effort(message: wire.Outgoing, state: State) -> State {
  case send(message, state) {
    Ok(sent) -> sent
    Error(#(_, kept)) -> kept
  }
}

@internal
pub fn write_envelope(state: State, seq: Int, ack: Int, frame: String) -> Nil {
  write(state, wire.envelope(seq, ack, frame))
}

@internal
pub fn write(state: State, data: StringTree) -> Nil {
  driver_wire.write_transport(option.map(state.conn, to_transport), data)
}

// ---- probes and cell deadlines ----

@internal
pub fn probe_state(state: State) -> driver_probes.ProbeState {
  driver_probes.ProbeState(
    armed: state.probe_armed,
    seq: state.probe_seq,
    outstanding: state.probe_outstanding,
    misses: state.probe_misses,
    cpu: state.probe_cpu,
    unresponsive: state.unresponsive,
  )
}

@internal
pub fn abandon_probe(state: State) -> State {
  use <- bool.guard(when: state.probe_started_us == None, return: state)
  metrics.count(metric.ProbeAbandoned)
  State(..state, probe_started_us: None)
}

@internal
pub fn apply_probe(state: State, probe: driver_probes.ProbeState) -> State {
  case probe.misses > state.probe_misses {
    True -> metrics.count(metric.ProbeTick)
    False -> Nil
  }
  State(
    ..state,
    probe_armed: probe.armed,
    probe_seq: probe.seq,
    probe_outstanding: probe.outstanding,
    probe_misses: probe.misses,
    probe_cpu: probe.cpu,
    unresponsive: probe.unresponsive,
  )
}

/// What the driver remembers of a cell it sent: its deadline, when it went,
/// its first line for the displays the kernel would have written, and
/// whether the kernel journals it.
@internal
pub fn starting(id: String, data: String, timeout: Int, state: State) -> State {
  case driver_codec.decode_started(data) {
    Ok(#(summary, title, durable)) ->
      State(
        ..state,
        started: dict.insert(
          state.started,
          id,
          Started(
            timeout:,
            at: state.clock.now(),
            summary:,
            durable:,
            started_at: state.clock.wall(),
            title:,
          ),
        ),
      )
    // A snapshot or restore: no cell to background or journal.
    Error(Nil) -> state
  }
}

/// A cell answered as backgrounded runs on, with its deadline kept here.
/// Any other result ends the driver's interest in it.
fn ended(id: String, status: Option(CellStatus), state: State) -> State {
  use <- bool.guard(
    when: status != Some(cell_status.Backgrounded),
    return: State(
      ..state,
      started: dict.delete(state.started, id),
      running: dict.delete(state.running, id),
    ),
  )
  case dict.get(state.started, id) {
    Ok(entry) -> backgrounded(id, entry, False, state)
    Error(Nil) -> state
  }
}

@internal
pub fn backgrounded(
  id: String,
  entry: Started,
  synthesized: Bool,
  state: State,
) -> State {
  let due =
    driver_probes.backgrounded_due(
      entry.at,
      entry.timeout,
      state.clock.now(),
      synthesized,
    )
  let token = reference.new()
  let _timer = state.clock.after(due, Backstop(id, token))
  State(
    ..state,
    running: dict.insert(
      state.running,
      id,
      Running(
        timeout: entry.timeout,
        at: entry.at,
        started_at: entry.started_at,
        summary: entry.summary,
        title: entry.title,
        durable: entry.durable,
        synthesized:,
        timer: token,
      ),
    ),
    started: dict.delete(state.started, id),
  )
}

@internal
pub fn journal_wedged(note: String, state: State) -> Nil {
  let now = state.clock.now()
  let cells =
    dict.to_list(state.running)
    |> list.map(fn(entry) {
      let #(id, cell) = entry
      driver_codec.EndedCell(
        id,
        cell_status.Interrupted,
        driver_codec.seconds(now - cell.at),
        cell.summary,
        note,
      )
    })
  driver_probes.journal_wedged(state.host, note, cells, process.sleep)
}

@internal
pub fn link_handle(state: State) -> driver_wire.LinkHandle {
  driver_wire.LinkHandle(
    owner: state.owner,
    link: state.link,
    kack: state.kack,
    kdropped: state.kdropped,
  )
}

// ---- connections and tables ----

fn to_transport(conn: Conn) -> driver_wire.Transport {
  case conn {
    Bridge(port) -> driver_wire.BridgePort(port)
    Relay(pid) -> driver_wire.RelayPid(pid)
  }
}

@internal
pub fn from_transport(transport: driver_wire.Transport) -> Conn {
  case transport {
    driver_wire.BridgePort(port) -> Bridge(port)
    driver_wire.RelayPid(pid) -> Relay(pid)
  }
}

@internal
pub fn conn_close(conn: Option(Conn)) -> Nil {
  driver_wire.close_transport(option.map(conn, to_transport))
}

/// The table `albedo_kernel_watch`, from kernel to the closure that tells
/// its watching session the kernel's facts changed.
fn watchers() -> Registry(Pid, fn() -> Nil) {
  registry.new(atom.create("albedo_kernel_watch"))
}

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(Atom)) -> Table

@external(erlang, "ets", "insert")
fn ets_insert(table: Table, entry: #(Key, Published)) -> Bool

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Table, key: Key) -> List(#(Key, Published))
