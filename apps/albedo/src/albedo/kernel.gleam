//// One trusted CPython process per session. POSIX, Python 3.15+.

import albedo/kernel/cell_metrics
import albedo/kernel/driver
import albedo/kernel/driver/owner as driver_owner
import albedo/kernel/execution/state_file
import albedo/kernel/link
import albedo/kernel/process/restart_log
import albedo/kernel/process/spare
import albedo/kernel/process/supervision.{type Remote, Remote}
import albedo/kernel/protocol/cell_status.{type CellStatus}
import albedo/kernel/protocol/wire
import albedo/platform/host/environment
import albedo/platform/host/python_tree
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo/workspace/ssh
import albedo_bytes/ids
import albedo_clock
import albedo_env/log
import albedo_model as types
import albedo_sdk/hosts
import albedo_sdk/image
import albedo_sdk/kernel.{type Job} as sdk_kernel
import albedo_sdk/location
import albedo_sdk/settings
import albedo_sdk/store
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A kernel's driver (`kernel/driver.gleam`), addressed by its pid.
pub type Kernel =
  sdk_kernel.Kernel

pub type Spare =
  spare.Spare

/// Last published live cells and jobs; unknown never means idle.
pub fn live_work(kernel: Kernel) -> Result(Int, Nil) {
  driver.live_work(kernel)
}

/// Whether the kernel holds more than its memory cap.
pub fn bloated(kernel: Kernel) -> Bool {
  driver.bloated(kernel)
}

/// A spare for `owner` that has imported `modules` (`albedo_plugins` names).
pub fn start_spare(
  owner: process.Pid,
  modules: List(String),
) -> Result(Spare, Error) {
  driver.start_spare(owner, modules) |> result.map_error(from_driver)
}

pub fn stop_spare(spare: Spare) -> Result(Nil, String) {
  driver.stop_spare(spare)
}

pub fn spare_current(spare: Spare) -> Bool {
  driver.spare_current(spare)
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

pub fn observation(kernel: Kernel) -> Result(Observation, Nil) {
  driver.observation(kernel) |> result.map(observed)
}

/// The kernel's instance id from the facts its driver last published, or None
/// when the driver is gone. No call: safe where a stop is being logged.
pub fn instance(kernel: Kernel) -> Option(String) {
  driver.instance(kernel)
}

/// The run jobs that will wake their session: every listed command job not
/// started as a service, local or remote. Callers ask this instead of reading
/// `service` or `kind` themselves.
pub fn awaited_jobs(observed: Observation) -> List(Job) {
  list.filter(observed.running_jobs, fn(job) {
    !job.service && job.kind != "cell"
  })
}

/// Whether the kernel runs a job that will wake its session.
pub fn awaits_jobs(observed: Observation) -> Bool {
  observed.awaited_remote_jobs > 0 || awaited_jobs(observed) != []
}

/// Whether the kernel runs any job or backgrounded cell that will wake its
/// session when it finishes: any non-service entry in `running_jobs`, or a
/// counted remote job.
pub fn awaits_wake(observed: Observation) -> Bool {
  observed.awaited_remote_jobs > 0
  || list.any(observed.running_jobs, fn(job) { !job.service })
}

pub type Error {
  Unavailable(String)
  Busy
  Lost
  Invalid(String)
  /// The cell outlived its deadline while the kernel was out of reach. It
  /// keeps running there; its result is journaled when the kernel is back.
  Detached
}

/// Formats a kernel error for logs and status messages.
pub fn describe_error(error: Error) -> String {
  case error {
    Unavailable(reason) -> "unavailable: " <> reason
    Busy -> "busy"
    Lost -> "lost"
    Invalid(reason) -> "invalid: " <> reason
    Detached -> "detached"
  }
}

pub type Outcome {
  Outcome(
    id: String,
    status: CellStatus,
    output: String,
    value: String,
    truncated: Bool,
    images: List(types.Image),
    /// Why an image the kernel sent could not be read; it is never sent on.
    image_errors: List(String),
    /// Wall seconds the cell ran; unknown for cells journaled before timing.
    duration: Option(Float),
  )
}

/// A live kernel reply. Only the outcome is stored or rendered; the journal
/// consumes the optional observation after a confirmed settlement.
pub type Report {
  Report(outcome: Outcome, observation: Option(cell_metrics.Observation))
}

fn start_native(boot: driver.Boot) -> Result(Kernel, Error) {
  driver_owner.start(boot) |> result.map_error(from_driver)
}

/// A soft interrupt preserves variables; a forced stop returns Lost.
pub fn execute(
  kernel: Kernel,
  id: String,
  code: String,
  timeout_ms: Int,
) -> Result(Outcome, Error) {
  run(
    kernel,
    id,
    None,
    code,
    timeout_ms,
    False,
    types.any_images,
    types.any_images.clip_budget,
    False,
    RuntimeCell,
  )
  |> result.map(fn(ran) { ran.0.outcome })
}

/// Only direct model calls save the source with the outgoing frame. Runtime
/// calls have already saved it or are not journaled.
pub type CellOrigin {
  ModelCell
  RuntimeCell
}

/// `images` are the session provider's limits: `show_image` refuses an image
/// over them, or any image for a text-only model, and `show_media` a clip the
/// model does not read, and the cell fails there, where the model can see why.
/// A failed cell also names the saved cell the error came from, which is a
/// `cells.run` copy when the failure was nested. `turn` is the turn whose call
/// this is, which `end_turn` in the cell names.
pub fn execute_saved(
  kernel: Kernel,
  id: String,
  turn: Option(String),
  code: String,
  timeout_ms: Int,
  images: types.ImageLimits,
  clip_room: Int,
  snapshots: Bool,
  origin: CellOrigin,
) -> Result(#(Report, Option(String)), Error) {
  run(
    kernel,
    id,
    turn,
    code,
    timeout_ms,
    True,
    images,
    clip_room,
    snapshots,
    origin,
  )
}

fn run(
  kernel: Kernel,
  id: String,
  turn: Option(String),
  code: String,
  timeout_ms: Int,
  durable: Bool,
  images: types.ImageLimits,
  clip_room: Int,
  snapshots: Bool,
  origin: CellOrigin,
) -> Result(#(Report, Option(String)), Error) {
  let size = string.code_unit_size(code)
  let size_error = case size > 1_048_576 {
    True ->
      Some(
        "cell is "
        <> int.to_string(size)
        <> " bytes (max 1048576 bytes, 1 MiB); cells.run cannot rerun a cell over 1 MiB",
      )
    False -> None
  }
  let timeout_error = case timeout_ms < 1 || timeout_ms > 3_600_000 {
    True ->
      Some(
        "timeout_ms "
        <> int.to_string(timeout_ms)
        <> " must be an integer from 1 to 3600000",
      )
    False -> None
  }
  case option.values([size_error, timeout_error]) {
    [_, ..] as errors -> Error(Invalid(string.join(errors, "; ")))
    [] -> {
      let command =
        wire.encode(wire.Execute(
          id:,
          turn:,
          code:,
          durable:,
          max_edge: types.max_image_edge,
          text_only: !types.takes_pictures(images),
          media: images.media,
          max_fps: images.fidelity.max_fps,
          clip_room: int.max(clip_room, 0),
          max_clip_bytes: images.max_clip_bytes,
          snapshots:,
          cell_metrics: metrics.enabled(),
          timeout_ms:,
        ))
      use response <- result.try(case origin {
        ModelCell -> {
          // Dispatch through the first reply, including the driver's outbox
          // commit but not response decoding, image reads or later settlement.
          use <- metrics.time(metric.CellReply)
          execute_native(kernel, id, command, timeout_ms, Some(code))
        }
        RuntimeCell -> execute_native(kernel, id, command, timeout_ms, None)
      })
      let decoder = {
        use report <- decode.then(report_decoder())
        use failed <- decode.optional_field(
          "failed",
          None,
          decode.optional(decode.string),
        )
        decode.success(#(report, failed))
      }
      json.parse(response, decoder)
      |> result.replace_error(Unavailable("invalid kernel response"))
    }
  }
}

/// What the kernel holds for a cell whose call a daemon restart cut off: its
/// result, or a backgrounded one when it still runs (the kernel wakes the
/// session when it ends). None when it knows no such cell, does not answer
/// before the `open_claims` deadline, or is out of reach or on another
/// bundle, which would end its link on a frame it does not know.
pub fn claim(kernel: Kernel, id: String) -> Option(Report) {
  let current = case stale(kernel) {
    Some(Bundle) | Some(Protocol) -> False
    _ -> True
  }
  let linked = case observation(kernel) {
    Ok(observed) -> observed.linked
    Error(_) -> False
  }
  let done =
    decode.optional_field(
      "done",
      None,
      decode.map(report_decoder(), Some),
      decode.success,
    )
  use <- bool.guard(!current || !linked, None)
  case claim_native(kernel, id) {
    Ok(reply) -> json.parse(reply, done) |> result.unwrap(None)
    Error(_) -> None
  }
}

/// Starts the deadline every `claim` until the next call shares: at most a
/// second, so a recovery of many calls still waits that long once.
pub fn open_claims(kernel: Kernel) -> Nil {
  driver.open_claims(kernel)
}

fn claim_native(kernel: Kernel, id: String) -> Result(String, String) {
  driver.cell_claim(kernel, id)
}

fn execute_native(
  kernel: Kernel,
  id: String,
  command: String,
  timeout_ms: Int,
  save: Option(String),
) -> Result(String, Error) {
  driver.execute(kernel, id, command, timeout_ms, save)
  |> result.map_error(from_driver)
}

/// Names carried across a kernel's life: saved or restored, and those that could not be.
pub type Saved {
  Saved(
    names: List(String),
    missed: List(#(String, String)),
    engine: String,
    defs: List(String),
    largest: List(#(String, Int)),
    /// Retained cell output and job book that did not come back; `None` for a
    /// state saved before the kernel reported it.
    output_lost: Option(List(String)),
    original_sha256: Option(String),
  )
}

/// Write the namespace to path. The kernel must be idle; a busy kernel answers Busy.
pub fn snapshot(
  kernel: Kernel,
  path: String,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  state(kernel, "snapshot", fn(id) { wire.Snapshot(id:, path:) }, timeout_ms)
}

/// Revive a namespace written earlier. A missing file is an ordinary Invalid error.
pub fn restore(
  kernel: Kernel,
  path: String,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  state(
    kernel,
    "restore",
    fn(id) { wire.Restore(id:, path:, originals: None) },
    timeout_ms,
  )
}

fn state(
  kernel: Kernel,
  id: String,
  frame: fn(String) -> wire.Outgoing,
  timeout_ms: Int,
) -> Result(Saved, Error) {
  use response <- result.try(execute_native(
    kernel,
    id,
    wire.encode(frame(id)),
    timeout_ms,
    None,
  ))
  json.parse(response, decode.field("state", saved_decoder(), decode.success))
  |> result.replace_error(Unavailable("invalid kernel response"))
  |> result.flatten
}

fn saved_decoder() -> decode.Decoder(Result(Saved, Error)) {
  let entry = {
    use name <- decode.field("name", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(name, reason))
  }
  let names = decode.list(decode.string)
  let entries = decode.list(entry)
  let largest_entry = {
    use name <- decode.field("name", decode.string)
    use bytes <- decode.field("bytes", decode.int)
    decode.success(#(name, bytes))
  }
  use saved <- decode.optional_field("saved", [], names)
  use restored <- decode.optional_field("restored", [], names)
  use skipped <- decode.optional_field("skipped", [], entries)
  use failed <- decode.optional_field("failed", [], entries)
  use engine <- decode.optional_field("engine", "", decode.string)
  use defs <- decode.optional_field("defs", [], names)
  use largest <- decode.optional_field(
    "largest",
    [],
    decode.list(largest_entry),
  )
  use output_lost <- decode.optional_field(
    "output_lost",
    None,
    decode.map(names, Some),
  )
  use original <- decode.optional_field(
    "original_sha256",
    None,
    decode.map(decode.string, Some),
  )
  use failure <- decode.optional_field("error", "", decode.string)
  decode.success(case failure {
    "" ->
      Ok(Saved(
        list.append(saved, restored),
        list.append(skipped, failed),
        engine,
        defs,
        largest,
        output_lost,
        original,
      ))
    message -> Error(Invalid(message))
  })
}

/// The kernel's own process id, for supervision and memory accounting.
pub fn os_pid(kernel: Kernel) -> Result(Int, Nil) {
  driver.os_pid(kernel)
}

/// Live background jobs the kernel still supervises, local groups plus remote
/// jobs its remote plugin reported. Zero when the kernel cannot answer.
pub fn job_count(kernel: Kernel) -> Int {
  driver.job_count(kernel)
}

/// Stop one background job's process group.
pub type StopError {
  JobNotFound
  StopFailed(String)
}

pub fn stop_job(kernel: Kernel, id: String) -> Result(Nil, StopError) {
  driver.stop_job(kernel, id)
  |> result.map_error(fn(error) {
    case error {
      driver.JobNotFound -> JobNotFound
      driver.StopFailed(detail) -> StopFailed(detail)
    }
  })
}

pub fn interrupt(kernel: Kernel) -> Nil {
  driver.interrupt(kernel)
}

/// End the kernel and every process group it owns. An error names what survived.
pub fn stop(kernel: Kernel) -> Result(Nil, String) {
  driver.stop(kernel)
}

fn stop_recorded_native(
  record: link.Record,
  remote: Option(Remote),
) -> Result(Nil, String) {
  driver.stop_recorded(record, remote)
}

/// Supervise a saved namespace directly; never boot or prepare one to delete it.
pub fn stop_recorded(
  store: store.Store,
  session: String,
) -> Result(Nil, String) {
  use published <- result.try(link.lookup(store, session))
  use staged <- result.try(link.staged(store, session))
  let records = option.values([published, staged])
  list.try_each(records, stop_recorded_instance(store, _))
}

fn stop_recorded_instance(
  store: store.Store,
  record: link.Record,
) -> Result(Nil, String) {
  use remote <- result.try(recorded_remote(record))
  use _ <- result.try(stop_recorded_native(record, remote))
  link.forget(store, record)
}

fn recorded_remote(record: link.Record) -> Result(Option(Remote), String) {
  case location.parse(record.cwd) {
    Ok(location.Remote(..) as at) -> {
      use target <- result.try(
        location.ssh_target(at)
        |> result.replace_error("invalid recorded remote location"),
      )
      use #(home, _) <- result.try(
        string.split_once(record.run_dir, remote_runs <> "/")
        |> result.replace_error("invalid recorded remote run directory"),
      )
      ssh.offline(target, home, Some(record.run_dir))
      |> result.map(fn(commands) { Some(Remote(commands, target)) })
    }
    Ok(location.Local(_)) -> Ok(None)
    Error(_) -> Error("invalid recorded kernel location")
  }
}

/// End the kernels orphaned for at least the idle limit (scaled like the
/// sweep's timer), and any past the newest `link.orphans_kept` now: the
/// signal ladder on the recorded kernel and job groups, then the run
/// directory. A failed stop keeps the orphan for the next sweep, unless it is
/// past the cap.
pub fn reap_orphans(store: store.Store, idle_ms: Int) -> Nil {
  let now = albedo_clock.system_ms()
  let limit = albedo_clock.delay_ms(idle_ms)
  link.orphans(store)
  |> list.index_map(fn(orphan, index) {
    reap_orphan(store, now, limit, orphan, index)
  })
  Nil
}

fn reap_orphan(
  store: store.Store,
  now: Int,
  limit: Int,
  orphan: #(link.Record, Int),
  index: Int,
) -> Nil {
  let #(record, orphaned_at) = orphan
  let surplus = index >= link.orphans_kept
  use <- bool.guard(when: !surplus && now - orphaned_at < limit, return: Nil)
  let stopped = {
    use remote <- result.try(recorded_remote(record))
    stop_recorded_native(record, remote)
  }
  log.warning(
    "kernel orphan "
    <> record.kernel
    <> case stopped {
      Ok(_) -> ": ended"
      Error(reason) -> ": could not be ended: " <> reason
    },
  )
  case stopped, surplus {
    Error(_), False -> Nil
    _, _ -> {
      let _forgotten = link.forget_orphan(store, record)
      Nil
    }
  }
  // An orphan is a kernel left behind by an earlier daemon; the sweep
  // ended it, and the line names it and why it went.
  restart_log.log(restart_log.describe(
    record.session,
    Some(record.kernel),
    None,
    case surplus {
      True -> restart_log.Budget
      False -> restart_log.Idle
    },
    None,
  ))
}

/// Let go of the kernel without ending it, as a daemon that is shutting down
/// does: it keeps its namespace and jobs for its grace period, and the next
/// `open` for its session attaches to it again.
pub fn detach(kernel: Kernel) -> Nil {
  driver.detach(kernel)
}

/// Set the inner-call reporting scope on the current attachment.
pub fn configure_hooks(
  kernel: Kernel,
  names: Option(List(String)),
) -> Result(Nil, Error) {
  driver.configure_hooks(kernel, names) |> result.map_error(from_driver)
}

/// Swap the live host RPC closure: a refreshed extension snapshot rebinds the
/// routes Python reaches without restarting the kernel, so skills.read and its
/// sibling routes resolve against the new catalog immediately. A host call
/// already in flight finishes on the routes it captured.
pub fn rebind(
  kernel: Kernel,
  host: fn(String, Dynamic) -> String,
) -> Result(Nil, Error) {
  driver.rebind(kernel, host) |> result.map_error(from_driver)
}

/// Drain up to 100 background completion notifications.
pub fn events(kernel: Kernel) -> List(String) {
  driver.events(kernel)
}

/// Post an unsolicited event frame to the kernel. The frame is persisted in
/// the kernel's outbox, so a kernel that is not greeted yet receives it on
/// attach and a reattach resends it; the kernel's sequence dedup drops the
/// repeat. `payload` is a typed JSON value. Fails when the kernel is out of reach or
/// the frame could not be persisted. A handler that must report something
/// does so with an ordinary host call, never an answer frame.
pub fn post_event(
  kernel: Kernel,
  name: String,
  payload: json.Json,
) -> Result(Nil, String) {
  driver.event(kernel, "event-" <> ids.random_hex(8), name, payload)
}

/// Run `notify` when this kernel's job facts change. The closure runs in the
/// port owner, which sees every job frame: it says a job started or ended, and
/// the caller re-observes rather than trusting a payload it did not measure.
pub fn watch(kernel: Kernel, notify: fn() -> Nil) -> Nil {
  driver.watch(kernel, notify)
}

pub fn unwatch(kernel: Kernel) -> Nil {
  driver.unwatch(kernel)
}

pub fn alive(kernel: Kernel) -> Bool {
  driver.alive(kernel)
}

/// Whether a stop already told the kernel to end. Its driver can outlive the
/// stop that failed to confirm every process, but serves nothing again.
pub fn stopped(kernel: Kernel) -> Bool {
  driver.stopped(kernel)
}

pub fn report_decoder() -> decode.Decoder(Report) {
  use outcome <- decode.then(outcome_decoder())
  use frame <- decode.map(decode.dynamic)
  Report(outcome, cell_metrics.read(frame))
}

pub fn outcome_decoder() -> decode.Decoder(Outcome) {
  use id <- decode.field("id", decode.string)
  use status <- decode.field("status", decode.string)
  use output <- decode.field("output", decode.string)
  use value <- decode.field("value", decode.string)
  use truncated <- decode.field("truncated", decode.bool)
  use encoded <- decode.optional_field("images", [], decode.list(image_entry()))
  use duration <- decode.optional_field(
    "duration",
    None,
    decode.map(decode.float, Some),
  )
  let #(images, image_errors) = read_images(encoded)
  let outcome = Outcome(
    id,
    _,
    output,
    value,
    truncated,
    images,
    image_errors,
    duration,
  )
  case cell_status.parse_wire(status) {
    Ok(status) -> decode.success(outcome(status))
    Error(Nil) -> decode.failure(outcome(cell_status.Failed), "cell status")
  }
}

fn image_entry() -> decode.Decoder(Result(#(String, Option(Float)), String)) {
  let sampled = {
    use data <- decode.field("data", decode.string)
    use fps <- decode.optional_field(
      "fps",
      Ok(None),
      decode.one_of(decode.map(decode.float, fn(fps) { Ok(Some(fps)) }), [
        decode.map(decode.int, fn(fps) { Ok(Some(int.to_float(fps))) }),
        decode.map(decode.dynamic, fn(_) { Error("fps must be a number") }),
      ]),
    )
    decode.success(result.map(fps, fn(fps) { #(data, fps) }))
  }
  decode.one_of(decode.map(decode.string, fn(data) { Ok(#(data, None)) }), [
    sampled,
    decode.at(["error"], decode.string) |> decode.map(Error),
    decode.at(["clip"], decode.string)
      |> decode.map(fn(_) { Error("the clip's bytes did not reach albedo") }),
  ])
}

/// One unreadable image costs only itself, not the cell's whole result.
/// Both lists keep the order the cell showed its images in.
fn read_images(
  encoded: List(Result(#(String, Option(Float)), String)),
) -> #(List(types.Image), List(String)) {
  let #(images, errors) =
    encoded
    |> list.index_map(fn(entry, index) {
      {
        use #(data, fps) <- result.try(entry)
        use image <- result.try(image.media_from_base64(data))
        types.with_fps(image, fps)
        |> result.map_error(fn(error) {
          case error {
            types.InvalidRequest(reason) -> reason
            _ -> "invalid fps"
          }
        })
      }
      |> result.map_error(fn(reason) {
        "image " <> int.to_string(index + 1) <> ": " <> reason
      })
    })
    |> result.partition
  // result.partition returns both lists reversed.
  #(list.reverse(images), list.reverse(errors))
}

/// A kernel no session will look for again.
pub fn local_with_plugins(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(Kernel, Error) {
  open(store, "local-" <> ids.random_hex(16), cwd, host, modules)
  |> result.map(fn(opened) { opened.0 })
}

fn paths() -> Result(#(String, String), Error) {
  python_tree.paths()
  |> result.map_error(fn(missing) {
    let python_tree.Unavailable(reason) = missing
    Unavailable(reason)
  })
}

/// How `open` came by the session's kernel.
pub type Opened {
  /// The recorded kernel answered: its namespace is the one the session left.
  Attached
  /// A new kernel booted. `lost_jobs` are the `#(id, command)` the recorded
  /// one was running when it was found gone, which ended with it, or, when
  /// `unreachable`, when no attach could reach it: it was orphaned instead.
  /// `fallback` is why the daemon's python tree failed at startup when the
  /// kernel had to start from the last tree that booted instead.
  Booted(
    lost_jobs: List(#(String, String)),
    loss_reason: Option(String),
    unreachable: Bool,
    fallback: Option(String),
  )
}

/// The session's kernel: the one it recorded, attached again, when that one
/// is still alive, otherwise a fresh one.
fn open(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(Kernel, Opened), Error) {
  open_with_spare(store, session, cwd, host, modules, None)
}

/// Open the session's kernel, consuming the supplied spare on every outcome.
/// A spare that cannot be stopped fails the open, and the kernel it booted is
/// stopped.
pub fn open_with_spare(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
) -> Result(#(Kernel, Opened), Error) {
  let opened = open_inner(store, session, cwd, host, modules, spare)
  let cleanup = case spare {
    Some(spare) -> stop_spare(spare)
    None -> Ok(Nil)
  }
  case cleanup, opened {
    Ok(_), _ -> opened
    Error(reason), Ok(#(kernel, _)) -> {
      let _stopped = stop(kernel)
      Error(Unavailable("spare cleanup failed: " <> reason))
    }
    Error(reason), Error(_) ->
      Error(Unavailable("spare cleanup failed: " <> reason))
  }
}

fn open_inner(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
) -> Result(#(Kernel, Opened), Error) {
  use _ <- result.try(
    reconcile_stages(store, session) |> result.map_error(Unavailable),
  )
  let wanted = modules
  use #(python, bridge) <- result.try(paths())
  let encoded = json.to_string(json.array(modules, json.string))
  case
    reattach(store, session, cwd, encoded, fn(record) {
      attach(store, record, host, encoded, python, bridge)
    })
  {
    Ok(kernel) -> Ok(#(kernel, Attached))
    Error(Nil) -> {
      // Read first: the new kernel's record clears what these hold.
      let #(lost_jobs, loss_reason, unreachable) = case
        link.orphaned(store, session)
      {
        Some(jobs) -> #(jobs, None, True)
        None -> {
          let #(jobs, reason) = link.lost_with_reason(store, session)
          #(jobs, reason, False)
        }
      }
      let booted = fn(value: #(Kernel, link.Record), fallback) {
        #(value.0, Booted(lost_jobs, loss_reason, unreachable, fallback))
      }
      use #(modules, runs, boot) <- result.try(booter_with_spare(
        store,
        cwd,
        host,
        modules,
        spare,
        Ok(#(python, bridge)),
      ))
      case boot_fresh(store, session, cwd, modules, runs, boot, False) {
        Ok(value) -> Ok(booted(value, None))
        Error(Unavailable(reason)) as failed ->
          boot_with_fallback(store, session, cwd, host, wanted, reason, failed)
          |> result.map(fn(pair) { booted(pair.0, pair.1) })
        Error(error) -> Error(error)
      }
    }
  }
}

fn boot_with_fallback(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  wanted: List(String),
  reason: String,
  failed: Result(#(Kernel, link.Record), Error),
) -> Result(#(#(Kernel, link.Record), Option(String)), Error) {
  case fallback_booter(store, cwd, host, wanted) {
    Error(Nil) -> result.map(failed, fn(value) { #(value, None) })
    Ok(#(modules, runs, boot)) -> {
      // Startup can fail after learning a fork's identity. Confirm its
      // recorded cleanup before replacing it with the fallback tree.
      use _ <- result.try(
        stop_recorded(store, session) |> result.map_error(Unavailable),
      )
      log.warning(
        "kernel for "
        <> session
        <> " failed to start from the current python tree ("
        <> reason
        <> "); starting it from the last tree that booted",
      )
      case boot_fresh(store, session, cwd, modules, runs, boot, False) {
        Ok(value) -> Ok(#(value, Some(reason)))
        Error(_) -> result.map(failed, fn(value) { #(value, None) })
      }
    }
  }
}

/// How to boot a local kernel from the last python tree a fresh kernel
/// started cleanly from, for a fresh boot the current tree just failed. A
/// remote kernel runs the bundle staged on its host, so it has none. The boot
/// claims the saved tree before it starts, so pruning spares it while the
/// kernel lives, and fails when pruning took it first.
fn fallback_booter(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(String, String, fn(link.Record) -> Result(Kernel, Error)), Nil) {
  case location.parse(cwd) {
    Ok(location.Remote(..)) -> Error(Nil)
    _ -> {
      use found <- result.try(python_tree.fallback_paths())
      use #(modules, runs, boot) <- result.map(
        booter_with_spare(store, cwd, host, modules, None, Ok(found))
        |> result.replace_error(Nil),
      )
      #(modules, runs, fn(record: link.Record) {
        use _ <- result.try(
          python_tree.claim(found.1, record.run_dir)
          |> result.map_error(Unavailable),
        )
        boot(record)
      })
    }
  }
}

/// Prepare a replacement beside the currently published namespace.
fn stage(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(Kernel, link.Record), Error) {
  use _ <- result.try(
    reconcile_stages(store, session) |> result.map_error(Unavailable),
  )
  use #(modules, runs, boot) <- result.try(booter(store, cwd, host, modules))
  boot_fresh(store, session, cwd, modules, runs, boot, True)
}

fn boot_fresh(
  store: store.Store,
  session: String,
  cwd: String,
  modules: String,
  runs: String,
  boot: fn(link.Record) -> Result(Kernel, Error),
  staged: Bool,
) -> Result(#(Kernel, link.Record), Error) {
  let record = link.fresh(session, cwd, modules, runs)
  use _ <- result.try(
    case staged {
      False -> link.create(store, record)
      True -> link.stage(store, record)
    }
    |> result.map_error(Unavailable),
  )
  case boot(record) {
    Ok(kernel) -> Ok(#(kernel, record))
    Error(error) -> {
      let cleanup = {
        use staged <- result.try(link.staged(store, record.session))
        case staged {
          Some(saved) if saved.kernel == record.kernel ->
            stop_recorded_instance(store, saved)
          _ -> Ok(Nil)
        }
      }
      case cleanup {
        Ok(_) -> Error(error)
        Error(reason) ->
          Error(Unavailable(
            describe(error) <> "; staged cleanup failed: " <> reason,
          ))
      }
    }
  }
}

/// The session's recorded kernel attached again, never a fresh one.
pub fn resume(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Option(Kernel) {
  case paths() {
    Ok(#(python, bridge)) -> {
      let modules = json.to_string(json.array(modules, json.string))
      reattach(store, session, cwd, modules, fn(record) {
        attach(store, record, host, modules, python, bridge)
      })
      |> option.from_result
    }
    Error(_) -> None
  }
}

/// Every session with a recorded kernel, and the workspace it booted in.
/// Sessions of kernels nobody looks for again are left to their grace.
pub fn recorded(store: store.Store) -> List(#(String, String)) {
  link.all(store)
  |> list.filter(fn(record) { !string.starts_with(record.session, "local-") })
  |> list.map(fn(record) { #(record.session, record.cwd) })
}

/// How to start a fresh kernel for this workspace and module set,
/// with the modules as the record stores them and the directory new run
/// directories go under (an error when a fresh kernel can't boot there now).
fn booter(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
) -> Result(#(String, String, fn(link.Record) -> Result(Kernel, Error)), Error) {
  booter_with_spare(store, cwd, host, modules, None, paths())
}

fn booter_with_spare(
  store: store.Store,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  spare: Option(Spare),
  paths: Result(#(String, String), Error),
) -> Result(#(String, String, fn(link.Record) -> Result(Kernel, Error)), Error) {
  use #(python, bridge) <- result.try(paths)
  use #(path, runs, remote) <- result.try(fresh_place(cwd))
  let modules = json.to_string(json.array(modules, json.string))
  Ok(
    #(modules, runs, fn(record) {
      let boot = recorded_boot(store, record, host, modules, python, bridge)
      start_native(driver.Boot(..boot, cwd: path, remote:, spare:, fresh: True))
    }),
  )
}

fn attach(
  store: store.Store,
  record: link.Record,
  host: fn(String, Dynamic) -> String,
  modules: String,
  python: String,
  bridge: String,
) -> Result(Kernel, Error) {
  use remote <- result.try(
    recorded_remote(record) |> result.map_error(Unavailable),
  )
  let boot = recorded_boot(store, record, host, modules, python, bridge)
  start_native(driver.Boot(..boot, remote:))
}

fn recorded_boot(
  store: store.Store,
  record: link.Record,
  host: fn(String, Dynamic) -> String,
  modules: String,
  python: String,
  bridge: String,
) -> driver.Boot {
  driver.Boot(
    owner: store.owner(store),
    python: python,
    bridge: bridge,
    cwd: record.cwd,
    host: host,
    modules: modules,
    link: link.bind(store, record),
    run_dir: record.run_dir,
    kernel: record.kernel,
    token: record.token,
    grace: environment.grace(),
    out_seq: record.out_seq,
    owned: record.owned,
    session: record.session,
    fresh: False,
    remote: None,
    spare: None,
  )
}

/// The recorded kernel, when it still answers and still fits this session.
/// One that is gone leaves the jobs that ended with it in the link's ledger.
fn reattach(
  store: store.Store,
  session: String,
  cwd: String,
  modules: String,
  boot: fn(link.Record) -> Result(Kernel, Error),
) -> Result(Kernel, Nil) {
  case link.find(store, session) {
    None -> Error(Nil)
    Some(record) ->
      case boot(record) {
        // Gone: no kernel at its socket, or one that refused its token. The
        // port owner forgets what it found gone. Any other failure proves
        // nothing, so the record stays for the kernel's next attach.
        Error(Lost) -> {
          case link.lost_with_reason(store, record.session) {
            #([], None) -> link.lose(store, record)
            _ -> Nil
          }
          let _forgotten = link.forget(store, record)
          Error(Nil)
        }
        Error(_) -> Error(Nil)
        Ok(kernel) if record.cwd == cwd && record.modules == modules ->
          Ok(kernel)
        // Another module set: kept, like an older bundle, and swapped at the
        // session's next idle moment so its variables come along.
        Ok(kernel) if record.cwd == cwd -> {
          mark_stale(kernel, Modules)
          Ok(kernel)
        }
        // Another workspace is a move, which never keeps the namespace.
        Ok(kernel) -> {
          log.warning(
            "kernel "
            <> record.kernel
            <> " belongs to another workspace; replacing it",
          )
          link.lose(store, record)
          restart_log.log(restart_log.describe(
            record.session,
            Some(record.kernel),
            None,
            restart_log.User,
            None,
          ))
          let _stopped = stop(kernel)
          Error(Nil)
        }
      }
  }
}

/// Provision a remote environment only when starting a new kernel.
fn fresh_place(
  cwd: String,
) -> Result(#(String, String, Option(Remote)), Error) {
  case location.parse(cwd) {
    Ok(location.Remote(path:, ..) as at) -> {
      use target <- result.try(
        location.ssh_target(at)
        |> result.replace_error(Invalid("not a remote location")),
      )
      use host <- result.try(
        ssh.ready(target, ssh.boot_wait_ms)
        |> result.map_error(fn(failure) {
          Unavailable(hosts.describe(target, failure))
        }),
      )
      Ok(#(path, host.home <> remote_runs, Some(Remote(host.commands, target))))
    }
    _ -> Ok(#(cwd, settings.home() <> "/run", None))
  }
}

const remote_runs = "/.albedo-remote/run"

pub fn promote_visit(
  store: store.Store,
  session: String,
  parent: String,
  cwd: String,
  visit: String,
  modules: List(String),
) -> Result(String, String) {
  use #(target, path) <- result.try(case location.parse(cwd) {
    Ok(location.Remote(user, host, path)) ->
      location.ssh_target(location.Remote(user, host, path))
      |> result.map(fn(target) { #(target, path) })
      |> result.replace_error("handoff requires a remote kernel")
    _ -> Error("handoff requires a remote kernel")
  })
  use host <- result.try(
    ssh.ready(target, ssh.boot_wait_ms)
    |> result.map_error(hosts.describe(target, _)),
  )
  let encoded = json.array(modules, json.string)
  let record =
    link.fresh(session, cwd, json.to_string(encoded), host.home <> remote_runs)
  use _ <- result.try(link.create(store, record))
  use _ <- result.try(ssh.promote(
    host,
    visit,
    json.object([
      #("visit", json.string(visit)),
      #("parent", json.string(parent)),
      #("cwd", json.string(path)),
      #("modules", encoded),
      #("run_dir", json.string(record.run_dir)),
      #("token", json.string(record.token)),
    ]),
  ))
  Ok(record.kernel)
}

/// Whether the session has a kernel on record, which a turn may wait to
/// attach to again even while its host is out of reach.
pub fn recorded_for(store: store.Store, session: String) -> Bool {
  option.is_some(link.find(store, session))
}

/// Why a kernel should give way to a current one.
pub type Stale {
  /// It runs another python bundle than the daemon's.
  Bundle
  /// It booted with another module set than its session has now.
  Modules
  /// It speaks another session protocol; only its frozen frames still work.
  Protocol
}

/// Why this kernel should be swapped; None while it is current.
pub fn stale(kernel: Kernel) -> Option(Stale) {
  driver.stale(kernel) |> option.map(stale_of)
}

pub fn mark_stale(kernel: Kernel, reason: Stale) -> Nil {
  driver.mark_stale(kernel, case reason {
    Bundle -> driver.Bundle
    Modules -> driver.Modules
    Protocol -> driver.Protocol
  })
}

/// What a swap carried: the names restored and those that were not, with why.
pub type Carried {
  Carried(reason: Stale, saved: Saved, stopped_jobs: List(String))
}

/// Replace a stale kernel with a fresh one on the current bundle and module
/// set, carrying its namespace: a snapshot in its own run directory, a fresh
/// kernel, a restore, then the old kernel and whatever jobs it still had end.
/// A busy kernel (a cell still running) answers Busy and stays; so does one
/// whose namespace could not be written, unless it speaks another protocol,
/// which is replaced with nothing carried.
pub type UpgradeFailure {
  UpgradeFailure(reason: Error, stopped_jobs: List(String))
}

pub fn upgrade(
  store: store.Store,
  session: String,
  cwd: String,
  host: fn(String, Dynamic) -> String,
  modules: List(String),
  old: Kernel,
) -> Result(#(Kernel, Carried), UpgradeFailure) {
  let prepared = {
    use reason <- result.try(
      stale(old) |> option.to_result(Invalid("the kernel is current")),
    )
    use record <- result.try(
      link.lookup(store, session) |> result.map_error(Unavailable),
    )
    use record <- result.try(
      record
      |> option.to_result(Unavailable("the session has no recorded kernel")),
    )
    let path = record.run_dir <> "/namespace.state"
    use saved <- result.try(save_before_upgrade(old, path, reason))
    use staged <- result.try(stage(store, session, cwd, host, modules))
    Ok(#(reason, path, saved, staged))
  }
  use #(reason, path, saved, #(kernel, staged)) <- result.try(
    prepared |> result.map_error(fn(error) { UpgradeFailure(error, []) }),
  )
  // The instance the session had, as its driver names it, for the log line.
  let old_instance = instance(old)
  let validated = {
    use observed <- result.try(
      observation(kernel)
      |> result.replace_error(Unavailable(
        "staged kernel observation unavailable",
      )),
    )
    use _ <- result.try(case observed.linked && observed.stale == None {
      True -> Ok(Nil)
      False ->
        Error(Unavailable("replacement kernel is not current and attached"))
    })
    use restored <- result.try(restore_upgrade_snapshot(
      saved,
      kernel,
      session,
      cwd,
      path,
    ))
    use _ <- result.try(
      link.ready(store, staged) |> result.map_error(Unavailable),
    )
    Ok(restored)
  }
  let completed = {
    use restored <- result.try(
      validated |> result.map_error(fn(error) { UpgradeFailure(error, []) }),
    )
    use stopped <- result.try(
      driver.stop_jobs(old)
      |> result.map_error(fn(reason) { UpgradeFailure(Unavailable(reason), []) }),
    )
    use _ <- result.try(
      link.publish(store, staged)
      |> result.map_error(fn(reason) {
        UpgradeFailure(Unavailable(reason), stopped)
      }),
    )
    Ok(#(kernel, Carried(reason, restored, stopped)))
  }
  case completed {
    Ok(#(kernel, _) as value) -> {
      restart_log.log(restart_log.describe(
        session,
        old_instance,
        instance(kernel),
        restart_log.Upgrade,
        None,
      ))
      Ok(value)
    }
    Error(failure) -> cleanup_failed_upgrade(kernel, failure)
  }
}

fn save_before_upgrade(
  old: Kernel,
  path: String,
  reason: Stale,
) -> Result(Option(Saved), Error) {
  case snapshot(old, path, state_timeout), reason {
    Ok(saved), _ -> Ok(Some(saved))
    Error(_), Protocol -> Ok(None)
    Error(error), _ -> Error(error)
  }
}

fn restore_upgrade_snapshot(
  saved: Option(Saved),
  kernel: Kernel,
  session: String,
  cwd: String,
  path: String,
) -> Result(Saved, Error) {
  case saved {
    None ->
      Ok(Saved(
        [],
        [#("namespace", "the old kernel could not save it")],
        "",
        [],
        [],
        None,
        None,
      ))
    Some(snapshot) -> {
      // The old run directory is removed when its kernel stops. Keep its
      // original alongside the durable session checkpoint across that swap.
      use durable <- result.try(
        state_file.path(settings.home(), session)
        |> option.to_result(Invalid("session has no state file")),
      )
      let archive = state_file.originals(durable)
      let target =
        location.parse(cwd)
        |> result.replace_error(Nil)
        |> result.try(location.ssh_target)
        |> option.from_result
      let originals = case target {
        None -> Some(archive)
        Some(_) -> None
      }
      use restored <- result.try(state(
        kernel,
        "restore",
        fn(id) { wire.Restore(id:, path:, originals:) },
        state_timeout,
      ))
      use _ <- result.try(case target, restored.original_sha256 {
        Some(target), Some(digest) ->
          ssh.fetch_snapshot(target, path, archive, digest)
          |> result.map_error(Unavailable)
        _, _ -> Ok(Nil)
      })
      Ok(
        Saved(
          ..restored,
          // The restore reports the save's skips again.
          missed: list.unique(list.append(snapshot.missed, restored.missed)),
          largest: snapshot.largest,
        ),
      )
    }
  }
}

fn cleanup_failed_upgrade(
  kernel: Kernel,
  failure: UpgradeFailure,
) -> Result(a, UpgradeFailure) {
  case stop(kernel) {
    Ok(_) -> Error(failure)
    Error(cleanup) ->
      Error(UpgradeFailure(
        Unavailable(
          describe(failure.reason)
          <> "; replacement cleanup failed: "
          <> cleanup,
        ),
        failure.stopped_jobs,
      ))
  }
}

/// A failed replacement may have left a staged process whose shutdown was
/// not confirmed. Reap it before another boot can replace its durable identity.
fn reconcile_stages(
  storage: store.Store,
  session: String,
) -> Result(Nil, String) {
  use staged <- result.try(link.staged_if_available(storage, session))
  case staged {
    Some(record) -> stop_recorded_instance(storage, record)
    None -> Ok(Nil)
  }
}

/// Reap unpublished candidates left by a daemon that stopped during staging.
/// A ready candidate whose old link is absent was published by link.apply.
pub fn recover_staged(storage: store.Store) -> Result(Nil, String) {
  use stages <- result.try(link.stages(storage))
  list.try_each(stages, stop_recorded_instance(storage, _))
}

const state_timeout = 30_000

fn describe(error: Error) -> String {
  case error {
    Unavailable(message) | Invalid(message) -> message
    Busy -> "the kernel was busy"
    Lost -> "the kernel was lost"
    Detached -> "the kernel was out of reach"
  }
}

/// The kernel's types are this module's public contract. The driver keeps
/// its own, so it can sit below the modules that import this one.
fn from_driver(error: driver.Error) -> Error {
  case error {
    driver.Unavailable(message) -> Unavailable(message)
    driver.Busy -> Busy
    driver.Lost -> Lost
    driver.Invalid(message) -> Invalid(message)
    driver.Detached -> Detached
  }
}

fn stale_of(stale: driver.Stale) -> Stale {
  case stale {
    driver.Bundle -> Bundle
    driver.Modules -> Modules
    driver.Protocol -> Protocol
  }
}

fn observed(observation: driver.Observation) -> Observation {
  Observation(
    instance_id: observation.instance_id,
    build: observation.build,
    linked: observation.linked,
    stale: option.map(observation.stale, stale_of),
    live_job_count: observation.live_job_count,
    job_ids: observation.job_ids,
    running_jobs: observation.running_jobs,
    awaited_remote_jobs: observation.awaited_remote_jobs,
    busy: observation.busy,
  )
}
