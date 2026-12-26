//// An embeddable extension runtime with a shared ledger and session-owned Python kernels.

import albedo/acp/acp_overlay
import albedo/composition/composition
import albedo/composition/extensions
import albedo/composition/removed
import albedo/composition/selection
import albedo/generated/sql/runtime_sql
import albedo/generated/sql/workspace/worktree_sql
import albedo/kernel as python
import albedo/kernel/base
import albedo/kernel/events as kernel_events
import albedo/kernel/journal
import albedo/kernel/link
import albedo/observation/bus
import albedo/runtime/admission
import albedo/runtime/catalog as session_catalog
import albedo/runtime/clip_cost
import albedo/runtime/handler
import albedo/runtime/kernels
import albedo/runtime/media_copies
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo/runtime/tools as runtime_tools
import albedo/session/inbox
import albedo/session/session_configuration
import albedo/settings/core_settings
import albedo/storage/core_store
import albedo/usage/stats
import albedo/workspace/worktree
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_model as types
import albedo_process
import albedo_process/memo
import albedo_protect
import albedo_sdk/command
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/history as sdk_history
import albedo_sdk/hook
import albedo_sdk/key_environment.{type KeyEnvironment}
import albedo_sdk/media_facts
import albedo_sdk/oauth
import albedo_sdk/peers
import albedo_sdk/profiles as configuration
import albedo_sdk/settings
import albedo_sdk/startup
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/worktree as sdk_worktree
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import sqlight

/// The handle every caller holds; see `runtime/state`.
pub type Runtime =
  runtime_state.Runtime

/// A session's composition without a kernel; see `runtime/state`.
pub type Prepared =
  runtime_state.Prepared

/// A named extension context block, rendered only at request construction.
pub type ContextBlock =
  context_block.ContextBlock

/// One session's kernel and prepared composition; see `runtime/state`.
pub type Session =
  runtime_state.Session

pub type Origin =
  runtime_state.Origin

pub type KernelUpgrade =
  runtime_state.KernelUpgrade

pub type CompositionObservation =
  runtime_state.CompositionObservation

pub type LoadedObservation =
  runtime_state.LoadedObservation

pub type CatalogObservation =
  runtime_state.CatalogObservation

pub fn upgrade_async(
  runtime: Runtime,
  id: String,
  answer: fn(Result(KernelUpgrade, String)) -> Nil,
) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Preparation,
      id,
      runtime_state.Upgrade(id, _),
      answer,
      Error,
    )
  Nil
}

fn submit(
  runtime: Runtime,
  class: admission.Class,
  id: String,
  message: fn(fn(a) -> Nil) -> runtime_state.Message,
  answer: fn(a) -> Nil,
  failed: fn(String) -> a,
) -> Result(admission.Ticket, admission.Refusal) {
  let outcome =
    admission.submit(
      runtime.admission,
      class,
      id,
      fn(ticket) {
        message(fn(value) { admission.complete(ticket, fn() { answer(value) }) })
      },
      fn(reason) { answer(failed(reason)) },
    )
  case outcome {
    Ok(_) -> outcome
    Error(refusal) -> {
      answer(failed(refusal_reason(refusal)))
      outcome
    }
  }
}

fn call(
  runtime: Runtime,
  class: admission.Class,
  id: String,
  message: fn(Subject(a)) -> runtime_state.Message,
  timeout: Int,
  failed: fn(String) -> a,
) -> a {
  admission.call(runtime.admission, class, id, message, timeout, failed)
}

pub fn observe_composition(
  runtime: Runtime,
  home: String,
  id: String,
) -> Result(CompositionObservation, session_catalog.Failure) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.ObserveComposition(home, id, _),
    runtime_state.observe_call_ms,
    fn(reason) { Error(session_catalog.Failed(reason)) },
  )
}

/// One bounded read of the runtime actor, or why it could not answer.
fn ask(
  runtime: Runtime,
  timeout: Int,
  message: fn(Subject(Result(a, String))) -> runtime_state.Message,
  _what: String,
) -> Result(a, String) {
  call(runtime, admission.Observation, "", message, timeout, Error)
}

/// Sessions with an actual prepared composition; observing this set does not
/// prepare another session or attach its kernel.
pub fn loaded_sessions(runtime: Runtime) -> List(String) {
  call(runtime, admission.Observation, "", runtime_state.LoadedIDs, 5000, fn(_) {
    []
  })
}

/// Every kernel the runtime holds, by session, whether or not a session actor
/// has claimed it.
pub fn held_kernels(runtime: Runtime) -> List(#(String, Session)) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.HeldKernels,
    5000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Desired discovery and retained commands are independent observations. A
/// failed desired read cannot erase the composition the owner actually loaded.
pub fn observe_catalog(
  runtime: Runtime,
  home: String,
  id: String,
) -> Result(CatalogObservation, session_catalog.Failure) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.ObserveCatalog(home, id, _),
    runtime_state.observe_call_ms,
    fn(reason) { Error(session_catalog.Failed(reason)) },
  )
}

/// Observe retained loaded state even when desired discovery is unreadable.
pub fn observe_loaded(
  runtime: Runtime,
  id: String,
  waiting timeout: Int,
) -> Result(LoadedObservation, String) {
  ask(
    runtime,
    timeout,
    runtime_state.ObserveLoaded(id, _),
    "loaded observation",
  )
}

pub fn start(database: String) -> Result(Runtime, actor.StartError) {
  start_with_config(
    database,
    startup.measure("extension declarations", extensions.defaults),
  )
}

pub fn start_with_extensions(
  database: String,
  installed: List(extension.Extension),
) -> Result(Runtime, actor.StartError) {
  start_with_config(
    database,
    extensions.Config(
      installed,
      list.map(installed, fn(extension) { extension.name }),
    ),
  )
}

pub fn start_with_config(
  database: String,
  config: extensions.Config,
) -> Result(Runtime, actor.StartError) {
  start_with_options(database, config, default_options())
}

/// What a runtime takes from its surroundings besides its store and
/// extensions. A test replaces them to hold kernel boots and place time.
pub type Options {
  Options(
    /// Opens each session's kernel on a boot worker.
    open_kernel: runtime_state.KernelOpener,
    /// Spares to keep warm while released sessions wake.
    spares: Int,
    /// Monotonic milliseconds, for how long spares stay wanted.
    now: fn() -> Int,
    /// Warms one spare kernel, preloading the given modules.
    start_spare: fn(Pid, List(String)) -> Result(python.Spare, python.Error),
  )
}

/// The daemon's: real kernels, `ALBEDO_KERNEL_SPARES` spares (2 when
/// unset), and the monotonic clock.
pub fn default_options() -> Options {
  Options(
    open_kernel: kernels.open_with_spare,
    spares: spare_target(),
    now: albedo_clock.monotonic_ms,
    start_spare: python.start_spare,
  )
}

/// `start_with_config` with `options` in place of the daemon's own.
pub fn start_with_options(
  database: String,
  config: extensions.Config,
  options: Options,
) -> Result(Runtime, actor.StartError) {
  let Options(open_kernel:, spares:, now:, start_spare:) = options
  let installed = config.extensions
  let default_enabled = config.default_enabled
  // Extension setup includes schema creation and may wait on a busy disk.
  // Keep startup finite, but allow slow machines enough time to finish.
  actor.new_with_initialiser(60_000, fn(subject) {
    albedo_process.label(atom.create("albedo_runtime"), database)
    use ledger <- result.try(
      startup.measure("open connections", fn() {
        store.start(database, runtime_sql.configure_store, core_store.tables())
      })
      |> result.map_error(fn(error) {
        "could not open storage: " <> albedo_process.describe_start_error(error)
      }),
    )
    // A failed setup still owns the ledger: close it before the error escapes.
    use _ <- result.try(
      startup.measure("kernel storage", fn() { prepare_kernel_storage(ledger) })
      |> result.map_error(fn(error) {
        close_after_failed_start(ledger)
        error
      }),
    )
    use peer_registry <- result.try(start_runtime_peers(ledger, installed))
    use installation <- result.try(
      startup.measure("extensions", fn() {
        extension.install(
          installed,
          default_enabled,
          [base.name, ..core_settings.names()],
          extension.Startup(
            inbox.extension_inbox(),
            bus.invalidate,
            selection.capability(installed, default_enabled),
            peer_registry,
            extension.unscoped(ledger),
            kernel_events.capability(),
            acp_overlay.supplied,
          ),
        )
      })
      |> result.map_error(fn(error) {
        close_after_failed_start(ledger)
        error
      }),
    )
    let #(installed, quarantined) = installation
    list.each(quarantined, fn(failure) {
      log.warning(
        "extension " <> failure.name <> " is quarantined: " <> failure.reason,
      )
    })
    let harness = base.contribution()
    let installed =
      shared.publish(runtime_state.Installed(
        harness,
        installed,
        default_enabled,
        quarantined,
        extension.followers(config.extensions),
        extension.schedules(config.extensions),
        extension.cleaners(installed),
        extension.key_environment(config.extensions),
        selection.preload_modules(harness, installed, default_enabled),
        peer_registry,
      ))
    let admission =
      admission.start(
        subject,
        runtime_state.Submitted,
        runtime_state.CancelSubmitted,
      )
    process.send(subject, runtime_state.FillSpares)
    release_on_exit(installed)
    Ok(
      actor.initialised(runtime_state.State(
        ledger: ledger,
        sessions: dict.new(),
        compositions: dict.new(),
        desired: dict.new(),
        installed: installed,
        self: subject,
        admission: admission,
        current: None,
        requests: dict.new(),
        cancelled: [],
        withdrawn: [],
        discarded: [],
        booting: dict.new(),
        waiting: [],
        observing: 0,
        spares: [],
        spare_target: spares,
        // Monotonic time may be negative: no demand is "until now".
        spare_demand: now(),
        warming: dict.new(),
        retired_spares: [],
        unconfirmed_spares: 0,
        spare_retry: False,
        spare_timer: None,
        stopping: dict.new(),
        failed_stops: dict.new(),
        shutdown: None,
        closing: False,
        shutdown_waiters: [],
        preparing: dict.new(),
        commands: dict.new(),
        detaching: False,
        deferred: dict.new(),
        working: dict.new(),
        open_kernel: open_kernel,
        now: now,
        start_spare: start_spare,
      ))
      // Admitted workers are monitored; their exits arrive beside messages.
      |> actor.selecting(
        process.new_selector()
        |> process.select(subject)
        |> process.select_specific_monitor(
          process.monitor(admission.owner(admission)),
          fn(_) { runtime_state.AdmissionStopped },
        )
        |> process.select_monitors(runtime_state.WorkerExited),
      )
      |> actor.returning(runtime_state.Runtime(
        subject,
        ledger,
        installed,
        admission,
      )),
    )
  })
  |> actor.on_message(handler.handle)
  |> actor.start
  |> result.map(fn(started) { started.data })
}

fn start_runtime_peers(
  ledger: store.Store,
  installed: List(extension.Extension),
) -> Result(peers.Peers, String) {
  use #(peer_registry, stop_peers) <- result.try(
    peers.start(list.map(installed, fn(item) { item.name }))
    |> result.map_error(fn(error) {
      close_after_failed_start(ledger)
      error
    }),
  )
  use _ <- result.try(
    storage.stop_before_close(storage.host(ledger), stop_peers)
    |> result.map_error(fn(error) {
      stop_peers()
      close_after_failed_start(ledger)
      error
    }),
  )
  Ok(peer_registry)
}

pub fn ledger(runtime: Runtime) -> store.Store {
  runtime.ledger
}

pub fn peers(runtime: Runtime) -> peers.Peers {
  shared.read(runtime.installed).peers
}

/// The kernel's tables, whichever extensions are installed or enabled: every
/// session runs a kernel. The cell journal comes first, then the links that
/// reach detached kernels; then kernels a previous daemon left in this home's
/// run directories are recorded again. A failed reconciliation is reported
/// and leaves those kernels unrecorded; it does not stop the daemon.
fn prepare_kernel_storage(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(
    store.initialise(ledger, fn() {
      use _ <- result.try(journal.initialise(storage.host(ledger)))
      store.query(ledger, link.apply)
    }),
  )
  case albedo_protect.guarded(fn() { link.reconcile(ledger) }) {
    Ok(Nil) -> Nil
    Error(reason) -> log.warning("kernel identity reconciliation: " <> reason)
  }
  Ok(Nil)
}

/// Apply installed extensions' data upgrades after core storage is ready, before
/// opening sessions. Embedding hosts supply their own pre-upgrade backup path.
pub fn migrate(
  runtime: Runtime,
  home: String,
  backup: String,
) -> Result(List(#(String, Int)), String) {
  extension.migrate(
    installed(runtime),
    runtime.ledger,
    home,
    worktree.origins(),
    backup,
  )
}

/// The kernel's and the worktree service's cleanup for a deleted session,
/// then each installed extension's.
pub fn cleaners(runtime: Runtime) -> List(extension.Cleaner) {
  [
    link.forget_session,
    worktree_sql.forget_session,
    ..shared.read(runtime.installed).cleaners
  ]
}

pub fn open_session(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Session, python.Error) {
  use id <- result.try(kernels.checked_id(id))
  call(
    runtime,
    admission.Preparation,
    id,
    fn(reply) { runtime_state.Open(id, cwd, process.send(reply, _)) },
    180_000,
    fn(reason) { Error(python.Unavailable(reason)) },
  )
}

/// Ask for a session's kernel; `answer` runs once it is ready or has failed.
/// Kernels boot a few at a time outside this actor, so asking never blocks.
pub fn open_session_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Session, python.Error)) -> Nil,
) -> Nil {
  case kernels.checked_id(id) {
    Ok(id) -> {
      let _submitted =
        submit(
          runtime,
          admission.Preparation,
          id,
          runtime_state.Open(id, cwd, _),
          answer,
          fn(reason) { Error(python.Unavailable(reason)) },
        )
      Nil
    }
    Error(invalid) -> answer(Error(invalid))
  }
}

/// The session's composition for `cwd`, prepared without booting a kernel;
/// `answer` runs once it is ready or has failed.
pub fn prepare_session_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Prepared, python.Error)) -> Nil,
) -> Nil {
  case kernels.checked_id(id) {
    Ok(id) -> {
      let _submitted = prepare_session_request(runtime, id, cwd, answer)
      Nil
    }
    Error(invalid) -> answer(Error(invalid))
  }
}

/// Return the cancellation handle for the same preparation used by async callers.
pub fn prepare_session_request(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Prepared, python.Error)) -> Nil,
) -> Result(admission.Ticket, admission.Refusal) {
  case kernels.checked_id(id) {
    Error(invalid) -> {
      answer(Error(invalid))
      Error(admission.InvalidRequest)
    }
    Ok(id) ->
      submit(
        runtime,
        admission.Preparation,
        id,
        runtime_state.Prepare(id, cwd, _),
        answer,
        fn(reason) { Error(python.Unavailable(reason)) },
      )
  }
}

pub fn cancel_request_ticket(ticket: admission.Ticket) -> Nil {
  admission.cancel(ticket)
}

/// A cancellable kernel request for actors that own parked work.
pub fn open_session_request(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(Result(Session, python.Error)) -> Nil,
) -> Result(admission.Ticket, admission.Refusal) {
  case kernels.checked_id(id) {
    Error(invalid) -> {
      answer(Error(invalid))
      Error(admission.InvalidRequest)
    }
    Ok(id) ->
      submit(
        runtime,
        admission.Preparation,
        id,
        runtime_state.Open(id, cwd, _),
        answer,
        fn(reason) { Error(python.Unavailable(reason)) },
      )
  }
}

pub fn prepare_session(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Prepared, python.Error) {
  use id <- result.try(kernels.checked_id(id))
  call(
    runtime,
    admission.Preparation,
    id,
    fn(reply) { runtime_state.Prepare(id, cwd, process.send(reply, _)) },
    60_000,
    fn(reason) { Error(python.Unavailable(reason)) },
  )
}

/// The kernel-free part of a session.
pub fn prepared(session: Session) -> Prepared {
  runtime_state.Prepared(
    session.id,
    session.cwd,
    session.owner,
    session.composition,
    session.instructions,
    session.context,
    session.compaction_policy,
  )
}

/// Save a desired extension choice and apply it to an idle session.
pub fn reload_extension(
  runtime: Runtime,
  id: String,
  cwd: String,
  name: String,
  enabled: Bool,
) -> Result(Session, String) {
  use replaced <- result.try(change_extension(
    runtime,
    id,
    cwd,
    selection.SetSession(name, enabled),
  ))
  case replaced {
    Some(session) -> Ok(session)
    None ->
      open_session(runtime, id, cwd)
      |> result.map_error(string.inspect)
  }
}

/// Save and apply a choice. Callers owning a live session use `apply_change`
/// so failures also update their kernel handle.
fn change_extension(
  runtime: Runtime,
  id: String,
  cwd: String,
  change: selection.Change,
) -> Result(Option(Session), String) {
  application_result(apply_change(runtime, id, cwd, change))
}

/// Prepare the saved composition before replacing the running one. A live
/// kernel keeps its namespace through a route rebind or native state carry;
/// a parked session remains parked. Preparation and kernel work run outside
/// the runtime owner, while opens and further reloads wait for this decision.
pub fn reload_desired(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(Option(Session), String) {
  application_result(apply_desired(runtime, id, cwd))
}

pub fn apply_change(
  runtime: Runtime,
  id: String,
  cwd: String,
  change: selection.Change,
) -> runtime_state.Application {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Reload(id, cwd, change, _),
    180_000,
    runtime_state.ApplyFailed(None, _),
  )
}

pub fn apply_desired(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> runtime_state.Application {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.ReloadDesired(id, cwd, _),
    180_000,
    runtime_state.ApplyFailed(None, _),
  )
}

fn application_result(
  outcome: runtime_state.Application,
) -> Result(Option(Session), String) {
  case outcome {
    runtime_state.Applied(session:, ..) -> Ok(session)
    runtime_state.ApplyFailed(_, reason) -> Error(reason)
  }
}

/// The currently loaded prompt, without preparing or applying saved choices.
pub fn peek_prompt(
  runtime: Runtime,
  id: String,
) -> Option(#(String, List(ContextBlock))) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.PeekPrompt(id, _),
    10_000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Extension context blocks included in this session's system instructions.
pub fn context(prepared: Prepared) -> List(ContextBlock) {
  prepared.context
}

pub fn extension_summaries(
  runtime: Runtime,
  id: String,
) -> Result(List(extension.Summary), String) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.Summaries(id, _),
    10_000,
    Error,
  )
}

/// The `LinkedSummaryPlugin`s active in each named session's loaded
/// composition, for the host to run outside the runtime actor: none for a
/// session with no composition loaded. One read for every session, so a
/// link change takes one observation slot whatever its size. Waits at most
/// `timeout` ms.
pub fn linked_summaries(
  runtime: Runtime,
  ids: List(String),
  timeout: Int,
) -> Result(List(#(String, List(fn(List(String)) -> String))), String) {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.LinkedSummaries(ids, _),
    timeout,
    Error,
  )
}

/// Queue a reset before any later open sent by the same session process.
/// Its reply is consumed off-actor; an expired wait never repeats the reset.
pub fn reset_session_async(runtime: Runtime, id: String) -> Nil {
  admission.required(runtime.admission, id, admission.Reset, fn() {
    runtime_state.RequiredReset(id)
  })
}

/// Queue a restart before any later open sent by the same session process:
/// it stops the kernel the runtime holds for the session, or else the one
/// recorded for it, and keeps the composition. `answer` runs in the runtime
/// with the stop's outcome.
pub fn restart_session_async(
  runtime: Runtime,
  id: String,
  answer: fn(Result(Nil, String)) -> Nil,
) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Lifecycle,
      id,
      runtime_state.Restart(id, _),
      answer,
      Error,
    )
  Nil
}

/// Queue a forget without waiting for kernel shutdown.
pub fn forget_session_async(runtime: Runtime, id: String) -> Nil {
  admission.required(runtime.admission, id, admission.Forget, fn() {
    runtime_state.RequiredForget(id)
  })
}

/// Drop the kernel but keep its prepared composition.
pub fn reset_session(runtime: Runtime, id: String) -> Nil {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Reset(id, _),
    10_000,
    fn(reason) {
      reset_session_async(runtime, id)
      // nolint: avoid_panic -- Public non-Result API; dead or timed-out runtime is fatal after queuing async reset.
      panic as reason
    },
  )
}

/// Drop the session's kernel and its prepared composition together.
pub fn forget_session(runtime: Runtime, id: String) -> Nil {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Forget(id, _),
    10_000,
    fn(reason) {
      forget_session_async(runtime, id)
      // nolint: avoid_panic -- Public non-Result API; dead or timed-out runtime is fatal after queuing async forget.
      panic as reason
    },
  )
}

/// Remove runtime state only after supervising the actual recorded processes.
pub fn delete_session(runtime: Runtime, id: String) -> Result(Nil, String) {
  call(
    runtime,
    admission.Lifecycle,
    id,
    runtime_state.Delete(id, _),
    30_000,
    Error,
  )
}

/// This session's materialized commands and their state context, served from
/// the prepared composition without opening a kernel.
pub fn peek_commands(
  runtime: Runtime,
  id: String,
  cwd: String,
) -> Result(#(List(command.Command(command.Context)), command.Context), String) {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Peek(id, cwd, _),
    15_000,
    Error,
  )
}

/// Command reads reserve capacity before allocating their completion relay.
pub fn peek_commands_async(
  runtime: Runtime,
  id: String,
  cwd: String,
  answer: fn(
    Result(#(List(command.Command(command.Context)), command.Context), String),
  ) -> Nil,
) -> Nil {
  case
    admission.submit_subject(
      runtime.admission,
      admission.Preparation,
      id,
      runtime_state.Peek(id, cwd, _),
      15_000,
      answer,
      fn(reason) { answer(Error(reason)) },
    )
  {
    Ok(_) -> Nil
    Error(refusal) -> answer(Error(refusal_reason(refusal)))
  }
}

fn refusal_reason(refusal: admission.Refusal) -> String {
  case refusal {
    admission.Overloaded -> "runtime admission is full"
    admission.PayloadTooLarge ->
      "runtime request exceeds the admission payload budget"
    admission.OwnerStopped -> "runtime owner is unavailable"
    admission.InvalidRequest -> "invalid runtime session request"
  }
}

/// Closes the ledger of a runtime that failed to start. The start's own error
/// is what its caller gets, so a close that did not finish is logged.
fn close_after_failed_start(ledger: store.Store) -> Nil {
  case store.close(ledger) {
    Ok(Nil) -> Nil
    Error(_) ->
      log.warning(
        "runtime start: storage did not finish closing after the failure",
      )
  }
}

/// Releases `installed` once the calling process, the runtime actor, exits
/// however it ends. A shutdown releases it before answering; this covers a
/// crash, which nobody answers.
fn release_on_exit(installed: shared.Shared(runtime_state.Installed)) -> Nil {
  let owner = process.self()
  let _watcher =
    process.spawn_unlinked(fn() {
      let watched = process.monitor(owner)
      process.new_selector()
      |> process.select_specific_monitor(watched, fn(_) { Nil })
      |> process.selector_receive_forever
      shared.release(installed)
    })
  Nil
}

/// `stop_by` ten seconds from now, for callers with no deadline of their own.
pub fn stop(runtime: Runtime) -> Nil {
  stop_by(runtime, albedo_clock.monotonic_ms() + runtime_state.stop_call_ms)
}

/// Drains the runtime and closes its storage, answering by the monotonic
/// `deadline`. The storage close must finish `stop_reply_margin_ms` before
/// it, so the answer arrives in time. A caller with its own deadline, such as
/// the daemon's shutdown drain, passes it down so this wait ends first.
///
/// Panics with the reason when the storage close was not confirmed, so the
/// drain reports the step as failed instead of halting as if the database
/// were whole. The runtime releases its installed extensions itself as it
/// stops, whether or not the caller is still waiting: one that did not
/// answer may still be running, and its callers still read them.
pub fn stop_by(runtime: Runtime, deadline: Int) -> Nil {
  let answer =
    call(
      runtime,
      admission.Control,
      "",
      runtime_state.Stop(_, deadline - runtime_state.stop_reply_margin_ms),
      int.max(0, deadline - albedo_clock.monotonic_ms()),
      runtime_state.Unanswered,
    )
  case answer {
    runtime_state.RuntimeStopped(Ok(Nil)) -> Nil
    runtime_state.RuntimeStopped(Error(reason)) -> panic as reason
    runtime_state.Unanswered(reason) -> panic as reason
  }
}

/// From now on, closing a session or stopping the runtime lets its kernel go
/// instead of ending it: a daemon shutting down calls this first, so the
/// kernels keep their namespaces and jobs for the next daemon.
pub fn detach_kernels(runtime: Runtime) -> Nil {
  call(runtime, admission.Control, "", runtime_state.Detach, 10_000, fn(reason) {
    // nolint: avoid_panic -- Shutdown control call must confirm detach or fail the drain step.
    panic as reason
  })
}

/// Attach every recorded kernel again, one at a time in the background, so
/// a restarted daemon hears their late results and job wakes without waiting
/// for each session to need its kernel. A kernel that is gone is forgotten.
/// `awaited` hears each session whose kernel came back running a job that
/// will wake it, one not started as a service.
pub fn resume_kernels(runtime: Runtime, awaited: fn(String) -> Nil) -> Nil {
  let ledger = runtime.ledger
  let recovered =
    admission.background(runtime.admission, fn() {
      list.each(python.recorded(ledger), fn(entry) {
        let #(id, cwd) = entry
        call(
          runtime,
          admission.Preparation,
          id,
          runtime_state.Reattach(id, cwd, _),
          60_000,
          fn(_) { Nil },
        )
        case awaiting_jobs(runtime, id) {
          True -> awaited(id)
          False -> Nil
        }
      })
    })
  case recovered {
    Ok(_) -> Nil
    Error(refusal) -> log.warning(refusal_reason(refusal))
  }
  Nil
}

/// Reattach only a recorded kernel, without starting a replacement. A caller
/// reads held_kernels afterward to distinguish a live kernel from a dead record.
pub fn reattach_session(runtime: Runtime, id: String, cwd: String) -> Nil {
  call(
    runtime,
    admission.Preparation,
    id,
    runtime_state.Reattach(id, cwd, _),
    60_000,
    fn(reason) {
      // nolint: avoid_panic -- Public non-Result API; dead runtime is a fatal host invariant violation.
      panic as reason
    },
  )
}

/// Whether the kernel held for session `id` runs a job that will wake it,
/// one not started as a service. False when no kernel is held or it cannot
/// say. Answers without the session's actor, so any session may ask it of
/// another.
pub fn awaiting_jobs(runtime: Runtime, id: String) -> Bool {
  case observe_loaded(runtime, id, waiting: 5000) {
    Ok(runtime_state.LoadedObservation(kernel: Some(observed), ..)) ->
      python.awaits_jobs(observed)
    _ -> False
  }
}

pub fn origin(session: Session) -> Origin {
  session.origin
}

pub fn kernel_observation(session: Session) -> Result(python.Observation, Nil) {
  python.observation(session.kernel)
}

pub fn alive(session: Session) -> Bool {
  python.alive(session.kernel)
}

pub fn interrupt(session: Session) -> Nil {
  python.interrupt(session.kernel)
}

pub fn warnings(session: Session) -> List(String) {
  composition.warnings(session.composition)
}

pub fn prepared_warnings(prepared: Prepared) -> List(String) {
  composition.warnings(prepared.composition)
}

pub fn kernel_pid(session: Session) -> Result(Int, Nil) {
  python.os_pid(session.kernel)
}

/// Background jobs whose groups the kernel still owns, local or remote. A
/// released kernel would kill them, so the idle sweep keeps kernels with
/// live jobs alive.
pub fn job_count(session: Session) -> Int {
  python.job_count(session.kernel)
}

/// Stop one background job by id.
pub fn stop_job(session: Session, id: String) -> Result(Nil, python.StopError) {
  python.stop_job(session.kernel, id)
}

pub fn save_state(
  session: Session,
  path: String,
  timeout_ms: Int,
) -> Result(python.Saved, python.Error) {
  python.snapshot(session.kernel, path, timeout_ms)
}

pub fn load_state(
  session: Session,
  path: String,
  timeout_ms: Int,
) -> Result(python.Saved, python.Error) {
  python.restore(session.kernel, path, timeout_ms)
}

pub type Execution {
  Execution(cell_id: String, result: Result(python.Outcome, python.Error))
}

pub fn execute(
  runtime: Runtime,
  session: Session,
  code: String,
  timeout_ms: Int,
) -> Result(Execution, String) {
  use _ <- result.try(owned_by(runtime, session.owner))
  use id <- result.try(journal.begin(
    storage.host(runtime.ledger),
    session.id,
    code,
  ))
  let outcome =
    python.execute_saved(
      session.kernel,
      id,
      code,
      timeout_ms,
      types.any_images,
      types.any_images.clip_budget,
      False,
      False,
    )
    |> result.map(fn(ran) { ran.0 })
  use _ <- result.try(journal.settle(
    storage.host(runtime.ledger),
    id,
    outcome,
    [],
    None,
  ))
  Ok(Execution(id, outcome))
}

pub fn cell(runtime: Runtime, id: String) -> Result(journal.Cell, String) {
  journal.get(storage.host(runtime.ledger), id)
}

fn owned_by(runtime: Runtime, owner: store.Store) -> Result(Nil, String) {
  use <- bool.guard(when: owner == runtime.ledger, return: Ok(Nil))
  Error("session belongs to another runtime")
}

pub fn tools(prepared: Prepared) -> List(types.Tool) {
  runtime_tools.tools(prepared)
}

pub fn invoke(
  runtime: Runtime,
  session: Session,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> Result(#(types.Input, Bool), String) {
  runtime_tools.invoke(runtime, session, call, images, clip_room)
}

/// `call` as the python cell it stands for when it names a kernel binding
/// (`files.find`, `web_search`) and no tool: models trained on native tools
/// call the bindings directly. Any other call comes back unchanged.
pub fn as_cell(prepared: Prepared, call: types.ToolCall) -> types.ToolCall {
  runtime_tools.as_cell(prepared, call)
}

/// The answers for the calls a crash cut off, in order. The kernel's claims
/// share one deadline, which bounds how long the turn's opening waits.
pub fn recover_all(
  runtime: Runtime,
  session: Session,
  calls: List(types.ToolCall),
  images: types.ImageLimits,
  clip_room: Int,
) -> List(#(types.Input, Bool)) {
  runtime_tools.recover_all(runtime, session, calls, images, clip_room)
}

pub fn instructions(prepared: Prepared) -> String {
  string.concat(prepared.instructions)
}

/// Asks every hook this session composed about one step of its turn.
pub fn hook(prepared: Prepared, event: hook.Event) -> hook.Answer {
  hook.ask(
    composition.hooks(prepared.composition, prepared.id, prepared.cwd),
    event,
  )
}

/// Gets the durable answer recorders from the active turn's composition.
pub fn external_answer_recorders(
  prepared: Prepared,
) -> List(
  fn(sqlight.Connection, extension.ExternalAnswer) -> Result(Nil, String),
) {
  composition.extensions(prepared.composition)
  |> list.flat_map(extension_answer_recorders)
}

fn extension_answer_recorders(
  owner: extension.Extension,
) -> List(
  fn(sqlight.Connection, extension.ExternalAnswer) -> Result(Nil, String),
) {
  let name = owner.name
  list.filter_map(owner.plugins, fn(plugin) {
    case plugin {
      extension.ExternalAnswerPlugin(record) ->
        Ok(fn(conn, answer) {
          albedo_protect.guarded(fn() { record(conn, answer) })
          |> result.map_error(fn(error) {
            "extension " <> name <> " could not record its answer: " <> error
          })
        })
      _ -> Error(Nil)
    }
  })
}

/// Tells every extension this session composed about one of its events.
pub fn observe(
  prepared: Prepared,
  handle: extension.Session,
  event: extension.SessionEvent,
) -> Nil {
  list.each(composition.observers(prepared.composition), fn(observe) {
    observe(handle, event)
  })
}

pub fn compaction_name(prepared: Prepared) -> Option(String) {
  extension.compaction(composition.extensions(prepared.composition))
  |> option.map(fn(strategy) { strategy.name })
}

fn synthetic_entries(
  session: String,
  inputs: List(types.Input),
) -> List(transcript.Entry) {
  list.index_map(inputs, fn(input, index) {
    transcript.Entry(
      input,
      None,
      None,
      None,
      Some(transcript.SourceRef(session, index + 1)),
      None,
      True,
    )
  })
}

/// Compaction sees only durable conversation. Extension context belongs to the
/// system instructions, not the request history or durable transcript.
pub fn prepare_history_with(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
) -> Result(List(types.Input), String) {
  prepare_view_scoped(
    runtime,
    prepared,
    model,
    model,
    None,
    instructions,
    summarize,
    synthetic_entries(prepared.id, history),
    False,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    None,
    compaction.no_lifecycle,
  )
  |> result.map(fn(prepared) { compaction.row_inputs(prepared.rows) })
}

/// Whether the provider's catalog, or models.dev behind it, says the model
/// takes no images. A model no catalog describes is given the benefit of the
/// doubt, as it was before any catalog knew of it.
fn reads_text_only(info: Option(extension.ModelInfo)) -> Bool {
  case info {
    Some(info) ->
      info.input_modalities != []
      && !list.contains(info.input_modalities, "image")
    None -> False
  }
}

/// The model's catalogued output ceiling, or `extension.output_fallback`
/// without one, filled into every request that names no limit, so no wire
/// falls back to a default of its own; `extension.output_limit` clamps it to
/// the room the window leaves.
fn with_output_ceiling(
  upstream: extension.Upstream,
  info: Option(extension.ModelInfo),
) -> extension.Upstream {
  case upstream.output {
    extension.NoCeiling -> {
      let window = option.then(info, selection.raised_window)
      let output = case info {
        Some(extension.ModelInfo(max_output_tokens: Some(tokens), ..) as info) ->
          extension.ModelCeiling(tokens, window, catalogued(info))
        _ -> extension.FallbackCeiling(window)
      }
      let ceiled = extension.Upstream(..upstream, output:)
      extension.Upstream(..ceiled, stream: fn(request, on_event) {
        upstream.stream(extension.as_sent(ceiled, request), on_event)
      })
    }
    _ -> upstream
  }
}

/// Where a catalogued fact came from, as `/context` names it.
fn catalogued(info: extension.ModelInfo) -> String {
  case info.provider {
    "" -> info.source
    provider -> provider <> " " <> info.source
  }
}

/// The extensions enabled with no session override: what services run with.
pub fn global(runtime: Runtime) -> Result(List(extension.Extension), String) {
  let installed = shared.read(runtime.installed)
  let selected =
    selection.select(
      installed.extensions,
      selection.resolved_defaults(
        installed.extensions,
        installed.default_enabled,
      ),
      [],
    )
  use _ <- result.try(selection.validate_selection(selected))
  Ok(selected)
}

/// The extensions a session runs: its saved selection over the installed set.
fn enabled_for(
  runtime: Runtime,
  session: String,
) -> Result(List(extension.Extension), String) {
  let installed = shared.read(runtime.installed)
  selection.enabled(
    runtime.ledger,
    installed.extensions,
    installed.default_enabled,
    session,
  )
}

/// Publishes the global extension defaults `extensions.json` resolves to
/// when SQLite holds others, as after a hand edit of the file. Cheap when
/// they agree: one reader query and no lock.
pub fn reconcile_defaults(runtime: Runtime) -> Result(Nil, String) {
  let installed = shared.read(runtime.installed)
  selection.reconcile_defaults(
    runtime.ledger,
    installed.extensions,
    installed.default_enabled,
  )
  |> result.replace(Nil)
}

/// Immutable declarations are safe to inspect under a settings owner lock;
/// they do not call the composition actor or read mutable configuration.
pub fn installed(runtime: Runtime) -> List(extension.Extension) {
  shared.read(runtime.installed).extensions
}

/// The harness base every composition puts ahead of its selection.
pub fn base(runtime: Runtime) -> extension.Extension {
  shared.read(runtime.installed).base
}

/// The key environment lookups of every declared extension, quarantined ones
/// included. Pass it to every reader of key accounts: environment discovery
/// asks nothing else for the variables a catalog names.
pub fn key_environment(runtime: Runtime) -> KeyEnvironment {
  shared.read(runtime.installed).keys
}

pub fn quarantined(runtime: Runtime) -> List(extension.Quarantined) {
  shared.read(runtime.installed).quarantined
}

/// The worktree service over the providers enabled for `session`.
pub fn session_worktrees(
  runtime: Runtime,
  session: String,
) -> Result(sdk_worktree.Worktrees, String) {
  use enabled <- result.map(enabled_for(runtime, session))
  worktree.capability(extension.worktree_providers(enabled), followers(runtime))
}

/// The history and workspace followers of every declared extension,
/// quarantined ones included, in registry order.
pub fn followers(runtime: Runtime) -> List(follow.Follower) {
  shared.read(runtime.installed).followers
}

/// The due-schedule readers of every declared extension, quarantined ones
/// included, in registry order.
pub fn schedules(
  runtime: Runtime,
) -> List(fn(store.Store, Int) -> Result(List(extension.Due), String)) {
  shared.read(runtime.installed).schedules
}

/// What every installed extension, enabled or not, adds to stats reports:
/// its facts and its tools' names, in registry order. A quarantined extension
/// adds nothing.
pub fn stats_contributions(runtime: Runtime) -> stats.Contributions {
  let installed = installed(runtime)
  stats.Contributions(
    facts: extension.stats(installed),
    tool_names: extension.tool_names(installed),
  )
}

pub fn base_defaults(runtime: Runtime) -> List(String) {
  shared.read(runtime.installed).default_enabled
}

/// Refetch the model catalogs this session enables and every saved profile's
/// model list, on the caller's process.
pub fn reload_catalogs(
  runtime: Runtime,
  id: String,
) -> Result(List(#(String, Result(Nil, String))), String) {
  use enabled <- result.map(enabled_for(runtime, id))
  let home = settings.home()
  let profiles =
    configuration.providers(home)
    |> result.unwrap([])
    |> list.map(fn(profile) {
      let endpoint =
        configuration.settings(
          home,
          profile.name,
          decode.optional_field("baseUrl", "", decode.string, decode.success),
        )
        |> result.unwrap("")
        |> extension.clean_endpoint
      #(profile.extension, endpoint)
    })
  extension.reload_catalogs(enabled, profiles, key_environment(runtime))
}

pub fn logins(runtime: Runtime) -> List(oauth.Login) {
  extension.logins(installed(runtime))
}

pub fn model_names(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
) -> List(String) {
  extension.provider_model_names(
    installed(runtime),
    provider,
    endpoint,
    key_environment(runtime),
  )
}

/// The usable saved profiles that can run a session.
pub fn chat_profiles(
  runtime: Runtime,
  home: String,
) -> Result(List(configuration.Provider), configuration.Failure) {
  let installed = installed(runtime)
  configuration.providers(home)
  |> result.map(list.filter(_, extension.chats(installed, _)))
}

/// prefer the configured model in `keep` when several ids share a row
pub fn model_choices(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
  keep: List(String),
) -> List(String) {
  extension.provider_model_choices(
    installed(runtime),
    provider,
    endpoint,
    key_environment(runtime),
    keep,
  )
}

/// Whether `model_names` answers without waiting on a first fetch.
pub fn model_names_ready(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
) -> Bool {
  extension.provider_model_names_ready(
    installed(runtime),
    provider,
    endpoint,
    key_environment(runtime),
  )
}

/// One model a provider lists, with what the catalog knows about it.
pub type ListedModel {
  ListedModel(
    id: String,
    info: Option(extension.ModelInfo),
    efforts: List(types.Effort),
  )
}

pub fn listed_models(
  runtime: Runtime,
  provider: String,
  endpoint: Option(String),
  keep: List(String),
) -> List(ListedModel) {
  let enabled = global(runtime) |> result.unwrap([])
  model_choices(runtime, provider, endpoint, keep)
  |> list.map(fn(id) {
    let info = extension.model_info(enabled, provider, id, endpoint)
    let efforts =
      info
      |> option.map(fn(i) { i.efforts })
      |> option.unwrap([])
    ListedModel(id, info, efforts)
  })
}

/// The reasoning efforts the catalog publishes for a model the extension
/// named `provider` serves at `endpoint`.
fn model_efforts(
  runtime: Runtime,
  provider: String,
  model: String,
  endpoint: Option(String),
) -> List(types.Effort) {
  catalog_info(runtime, provider, model, endpoint)
  |> option.map(fn(info) { info.efforts })
  |> option.unwrap([])
}

/// What the enabled catalogs know of a model the extension named `provider`
/// serves at `endpoint`.
fn catalog_info(
  runtime: Runtime,
  provider: String,
  model: String,
  endpoint: Option(String),
) -> Option(extension.ModelInfo) {
  global(runtime)
  |> result.unwrap([])
  |> extension.model_info(provider, model, endpoint)
}

/// Provider/account-specific fast capability, without preparing a session kernel.
pub fn fast_mode(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
  effort: Option(String),
) -> extension.FastMode {
  case
    resolve_effort(runtime, home, profile, provider, model, effort),
    enabled_for(runtime, session)
  {
    Error(error), _ -> extension.FastUnknown(effort_error_text(error))
    _, Error(error) -> extension.FastUnknown(error)
    Ok(effort), Ok(selected) ->
      extension.fast_mode(
        selected,
        extension.ModelContext(
          home,
          session,
          profile,
          provider,
          model,
          protocol,
          effort,
          None,
          False,
          None,
          key_environment(runtime),
          extension.unscoped(ledger(runtime)),
        ),
      )
  }
}

/// reads the session's saved selection, not a running kernel.
pub fn tiers(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
  effort: Option(String),
  tier: Option(String),
) -> extension.Tiers {
  case
    resolve_effort(runtime, home, profile, provider, model, effort),
    enabled_for(runtime, session)
  {
    Error(error), _ -> extension.TiersUnknown(effort_error_text(error))
    _, Error(error) -> extension.TiersUnknown(error)
    Ok(effort), Ok(selected) ->
      extension.tiers(
        selected,
        extension.ModelContext(
          home,
          session,
          profile,
          provider,
          model,
          protocol,
          effort,
          tier,
          False,
          None,
          key_environment(runtime),
          extension.unscoped(ledger(runtime)),
        ),
      )
  }
}

/// Resolve one account/bearer capability snapshot for a whole model-list request.
/// Missing metadata is None (unknown), not an unsupported model.
pub fn cyber_catalog(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  protocol: types.Protocol,
) -> Option(Result(List(#(String, Option(Bool))), String)) {
  use owner <- option.then(
    extension.named(installed(runtime), provider) |> option.from_result,
  )
  use <- bool.guard(
    !list.any(owner.plugins, fn(plugin) {
      case plugin {
        extension.CyberCatalogPlugin(_) -> True
        _ -> False
      }
    }),
    None,
  )
  Some({
    use selected <- result.try(enabled_for(runtime, session))
    extension.cyber_catalog(
      selected,
      extension.ModelContext(
        home,
        session,
        profile,
        provider,
        "",
        protocol,
        None,
        None,
        False,
        None,
        key_environment(runtime),
        extension.unscoped(ledger(runtime)),
      ),
    )
  })
}

/// Check account-specific Blue advertisement without starting a kernel.
pub fn cyber_access(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
) -> Result(Bool, String) {
  use selected <- result.try(enabled_for(runtime, session))
  extension.cyber_access(
    selected,
    extension.ModelContext(
      home,
      session,
      profile,
      provider,
      model,
      protocol,
      None,
      None,
      False,
      None,
      key_environment(runtime),
      extension.unscoped(ledger(runtime)),
    ),
  )
}

/// The base url a saved profile names for its provider.
fn profile_endpoint(home: String, profile: String) -> Option(String) {
  configuration.settings(
    home,
    profile,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  )
  |> result.unwrap("")
  |> extension.clean_endpoint
}

/// How to start the agent of `profile`, when the session enables the
/// extension it names and that extension runs its profiles through an agent
/// (`extension.AgentPlugin`). None for an ordinary provider profile.
pub fn agent_launch(
  runtime: Runtime,
  session: String,
  profile: configuration.Provider,
) -> Result(Option(extension.AgentLaunch), String) {
  use selected <- result.try(enabled_for(runtime, session))
  case extension.agent_launch(selected, profile.extension) {
    None -> Ok(None)
    Some(launch) -> launch(profile) |> result.map(Some)
  }
}

pub fn profile_efforts(
  runtime: Runtime,
  home: String,
  profile: String,
  provider: String,
  model: String,
) -> List(types.Effort) {
  let saved = configuration.settings(home, profile, decode.dynamic)
  efforts_for(runtime, profile, provider, saved, model)
}

/// Bind one saved-settings snapshot to the model listing.
pub fn profile_efforts_reader(
  runtime: Runtime,
  home: String,
  snapshot: Option(Dict(String, decode.Dynamic)),
) -> fn(String, String) -> List(types.Effort) {
  let saved = saved_snapshot(home, snapshot)
  fn(profile, model) {
    let settings = dict.get(saved, profile) |> result.replace_error("")
    efforts_for(runtime, profile, settings_extension(settings), settings, model)
  }
}

/// Bind one saved-settings snapshot to the catalog facts of each profile's
/// model, looked up at the profile's saved endpoint.
pub fn profile_model_info_reader(
  runtime: Runtime,
  home: String,
  snapshot: Option(Dict(String, decode.Dynamic)),
) -> fn(String, String) -> Option(extension.ModelInfo) {
  let saved = saved_snapshot(home, snapshot)
  fn(profile, model) {
    let settings = dict.get(saved, profile) |> result.replace_error("")
    catalog_info(
      runtime,
      settings_extension(settings),
      model,
      settings_endpoint(settings),
    )
  }
}

/// `snapshot`, or every saved profile's settings read once without it.
fn saved_snapshot(
  home: String,
  snapshot: Option(Dict(String, decode.Dynamic)),
) -> Dict(String, decode.Dynamic) {
  case snapshot {
    Some(saved) -> saved
    None ->
      configuration.every_settings(home, decode.dynamic)
      |> result.unwrap(dict.new())
      |> dict.to_list
      |> list.filter_map(fn(pair) {
        pair.1 |> result.map(fn(settings) { #(pair.0, settings) })
      })
      |> dict.from_list
  }
}

fn settings_extension(settings: Result(decode.Dynamic, String)) -> String {
  settings
  |> result.map(saved_extension)
  |> result.unwrap(configuration.default_extension())
}

fn settings_endpoint(
  settings: Result(decode.Dynamic, String),
) -> Option(String) {
  settings
  |> result.map(saved_endpoint)
  |> result.unwrap("")
  |> extension.clean_endpoint
}

fn efforts_for(
  runtime: Runtime,
  profile: String,
  provider: String,
  settings: Result(decode.Dynamic, String),
  model: String,
) -> List(types.Effort) {
  case effort_override(runtime, profile, provider, settings, model) {
    Some(efforts) -> efforts
    None -> model_efforts(runtime, provider, model, settings_endpoint(settings))
  }
}

fn saved_endpoint(settings: decode.Dynamic) -> String {
  decode.run(
    settings,
    decode.optional_field("baseUrl", "", decode.string, decode.success),
  )
  |> result.unwrap("")
}

fn saved_extension(settings: decode.Dynamic) -> String {
  decode.run(
    settings,
    decode.optional_field(
      "extension",
      configuration.default_extension(),
      decode.string,
      decode.success,
    ),
  )
  |> result.unwrap(configuration.default_extension())
}

/// The efforts the installed extension named by a saved profile allows.
pub fn profile_effort_override(
  runtime: Runtime,
  home: String,
  profile: String,
  model: String,
) -> option.Option(List(types.Effort)) {
  let saved = configuration.settings(home, profile, decode.dynamic)
  effort_override(runtime, profile, settings_extension(saved), saved, model)
}

fn effort_override(
  runtime: Runtime,
  profile: String,
  provider: String,
  settings: Result(decode.Dynamic, String),
  model: String,
) -> option.Option(List(types.Effort)) {
  installed(runtime)
  |> extension.profile_model(provider)
  |> option.then(fn(rules) {
    case
      settings
      |> result.try(fn(settings) {
        configuration.decode_saved(profile, settings)
        |> result.map_error(configuration.explain)
      })
    {
      Ok(saved) -> rules.efforts(saved, model)
      Error(_) -> Some([])
    }
  })
}

/// Why saved reasoning intent cannot be resolved.
pub type EffortError {
  /// The profile's saved effort is not one this model takes.
  SavedEffortUnsupported
  /// The choice names no reasoning effort.
  EffortUnknown(String)
  EffortProfile(configuration.Failure)
}

pub fn effort_error_text(error: EffortError) -> String {
  case error {
    SavedEffortUnsupported ->
      "saved profile effort is unsupported by this model"
    EffortUnknown(level) -> "unsupported reasoning effort: " <> level
    EffortProfile(failure) -> configuration.explain(failure)
  }
}

/// Resolve saved reasoning intent at the provider boundary: a saved level
/// becomes the effort requests ask for. Null retains legacy omission; reserved
/// choices never reach a provider encoder.
pub fn resolve_effort(
  runtime: Runtime,
  home: String,
  profile: String,
  provider: String,
  model: String,
  choice: Option(String),
) -> Result(Option(types.Effort), EffortError) {
  use configured <- result.try(case profile {
    "" -> Ok(None)
    _ ->
      configuration.named(home, profile)
      |> result.map(fn(p) { p.effort })
      |> result.map_error(EffortProfile)
  })
  decide_effort(
    choice,
    configured,
    fn() { profile_efforts(runtime, home, profile, provider, model) },
    fn() {
      let endpoint = case profile {
        "" -> None
        _ ->
          configuration.settings(home, profile, {
            use url <- decode.optional_field("baseUrl", "", decode.string)
            decode.success(url)
          })
          |> result.unwrap("")
          |> extension.clean_endpoint
      }
      let info =
        global(runtime)
        |> result.unwrap([])
        |> extension.model_info(provider, model, endpoint)
      option.then(info, fn(info) {
        option.then(info.default_effort, fn(level) {
          case
            info.default_effort_source == "albedo"
            || list.contains(info.efforts, level)
          {
            True -> Some(level)
            False -> None
          }
        })
      })
    },
    provider,
  )
}

/// The effort requests ask for, from the session's saved `choice` and its
/// profile's `configured` effort. `inherit` takes the profile's, which must
/// be one the model `supported` lists; `default` takes the catalog's
/// default for the model, or none; a level asks for itself; and a legacy
/// null omits the effort, except that Codex sessions saved before intents
/// keep the medium they were encoded as. `supported` and `catalog_default`
/// are read only when the choice needs them.
pub fn decide_effort(
  choice: Option(String),
  configured: Option(String),
  supported: fn() -> List(types.Effort),
  catalog_default: fn() -> Option(types.Effort),
  provider: String,
) -> Result(Option(types.Effort), EffortError) {
  use _ <- result.try(validate_inherited_effort(choice, configured, supported))
  case resolve_effort_choice(choice, configured) {
    Some("default") -> Ok(catalog_default())
    // Codex historically encoded null as medium. Keep old saved sessions stable.
    None if provider == "codex" -> Ok(Some(types.Medium))
    None -> Ok(None)
    Some(level) ->
      types.parse_effort(level)
      |> result.map(Some)
      |> result.replace_error(EffortUnknown(level))
  }
}

fn validate_inherited_effort(
  choice: Option(String),
  configured: Option(String),
  supported: fn() -> List(types.Effort),
) -> Result(Nil, EffortError) {
  case choice, configured {
    Some("inherit"), Some(level) if level != "default" && level != "inherit" ->
      case
        types.parse_effort(level) |> result.map(list.contains(supported(), _))
      {
        Ok(True) -> Ok(Nil)
        _ -> Error(SavedEffortUnsupported)
      }
    _, _ -> Ok(Nil)
  }
}

fn resolve_effort_choice(
  choice: Option(String),
  configured: Option(String),
) -> Option(String) {
  case choice, configured {
    Some("inherit"), Some("inherit") | Some("inherit"), None -> Some("default")
    Some("inherit"), value -> value
    value, _ -> value
  }
}

pub type UpstreamError {
  Profile(configuration.Failure)
  FastUnavailable(String)
  FastUnknown(String)
  TierUnavailable(String)
  TierUnknown(String)
  Other(String)
}

pub fn upstream_error_text(error: UpstreamError) -> String {
  case error {
    Profile(failure) -> configuration.explain(failure)
    FastUnavailable(reason) -> "fast mode unavailable: " <> reason
    FastUnknown(reason) -> "cannot verify fast mode: " <> reason
    TierUnavailable(reason) -> "tier unavailable: " <> reason
    TierUnknown(reason) -> "cannot verify tier: " <> reason
    Other(reason) -> reason
  }
}

fn check_fast(
  selected: List(extension.Extension),
  context: extension.ModelContext,
  fast: Bool,
) -> Result(Nil, UpstreamError) {
  use <- bool.guard(when: !fast, return: Ok(Nil))
  case extension.fast_mode(selected, context) {
    extension.FastAvailable(_, _) -> Ok(Nil)
    extension.FastUnavailable(reason) -> Error(FastUnavailable(reason))
    extension.FastUnknown(reason) -> Error(FastUnknown(reason))
  }
}

fn check_tier(
  selected: List(extension.Extension),
  context: extension.ModelContext,
  tier: Option(String),
) -> Result(Nil, UpstreamError) {
  case tier {
    None -> Ok(Nil)
    Some(id) ->
      case extension.tiers(selected, context) {
        extension.Tiers(list, _, _) ->
          case list.any(list, fn(item) { item.id == id }) {
            True -> Ok(Nil)
            False ->
              Error(TierUnavailable("this model does not offer the tier " <> id))
          }
        extension.TiersUnavailable(reason) -> Error(TierUnavailable(reason))
        extension.TiersUnknown(reason) -> Error(TierUnknown(reason))
      }
  }
}

pub fn upstream(
  runtime: Runtime,
  session: String,
  home: String,
  profile: String,
  provider: String,
  model: String,
  protocol: types.Protocol,
  effort: Option(String),
  tier: Option(String),
  fast: Bool,
  cyber_access: Option(String),
) -> Result(extension.Upstream, UpstreamError) {
  // A profile of an extension Albedo no longer has says so, instead of
  // failing on whatever that extension would have answered first.
  let has = list.map(installed(runtime), fn(item) { item.name })
  use _ <- result.try(case removed.notice(has, profile, provider) {
    Some(told) -> Error(Other(told))
    None -> Ok(Nil)
  })
  use edge <- result.try(case profile {
    "" -> Ok(None)
    _ ->
      configuration.named(home, profile)
      |> result.map(fn(profile) { profile.image_edge })
      |> result.map_error(Profile)
  })
  use effort <- result.try(
    resolve_effort(runtime, home, profile, provider, model, effort)
    |> result.map_error(fn(error) {
      case error {
        SavedEffortUnsupported | EffortUnknown(_) ->
          Other(effort_error_text(error))
        EffortProfile(failure) -> Profile(failure)
      }
    }),
  )
  use selected <- result.try(
    enabled_for(runtime, session) |> result.map_error(Other),
  )
  let context =
    extension.ModelContext(
      home,
      session,
      profile,
      provider,
      model,
      protocol,
      effort,
      tier,
      fast,
      cyber_access,
      key_environment(runtime),
      extension.unscoped(ledger(runtime)),
    )
  use _ <- result.try(check_fast(selected, context, fast))
  use _ <- result.try(check_tier(selected, context, tier))
  use _ <- result.try(case cyber_access {
    None -> Ok(Nil)
    Some("daybreak_blue") -> Ok(Nil)
    Some(_) -> Error(Other("unsupported cyber_access"))
  })
  use upstream <- result.map(
    extension.upstream(selected, context, profile_endpoint(home, profile))
    |> result.map_error(Other),
  )
  let info =
    extension.model_info(
      selected,
      provider,
      model,
      extension.clean_endpoint(upstream.endpoint),
    )
  let upstream =
    extension.Upstream(..upstream, resolved_effort: effort, model_info: info)
  let upstream = with_output_ceiling(upstream, info)
  let upstream = case reads_text_only(info) {
    True ->
      extension.Upstream(
        ..upstream,
        images: types.ImageLimits(..upstream.images, max_images: Some(0)),
      )
    False -> upstream
  }
  let facts =
    media_facts.lookup(
      provider,
      upstream.endpoint,
      model,
      upstream.images.frame_rate,
    )
  let upstream =
    extension.Upstream(
      ..upstream,
      images: types.ImageLimits(
        ..upstream.images,
        max_images: stricter(upstream.images.max_images, facts.max_images),
        media: read_media(
          info,
          upstream.images.media,
          upstream.endpoint <> "\n" <> model,
        ),
        clip_budget: int.min(
          upstream.images.clip_budget,
          types.request_clip_budget,
        ),
        max_clip_bytes: int.min(
          upstream.images.max_clip_bytes,
          types.max_clip_bytes,
        ),
        fidelity: facts.fidelity,
      ),
    )
  let upstream = case edge {
    None -> upstream
    Some(edge) ->
      extension.Upstream(
        ..upstream,
        images: types.ImageLimits(
          ..upstream.images,
          max_edge: int.min(edge, upstream.images.max_edge),
        ),
      )
  }
  readable_requests(upstream, ledger(runtime))
}

fn stricter(wire: Option(Int), facts: Option(Int)) -> Option(Int) {
  case wire, facts {
    Some(wire), Some(facts) -> Some(int.min(wire, facts))
    None, count | count, None -> count
  }
}

/// a model missing from the catalog keeps its last clip types, not none.
fn read_media(
  info: Option(extension.ModelInfo),
  media: List(String),
  route: String,
) -> List(String) {
  case info {
    None | Some(extension.ModelInfo(input_modalities: [], ..)) ->
      memo.get(media_read(), route)
      |> result.unwrap([])
      |> list.filter(list.contains(media, _))
    Some(info) -> {
      let read =
        list.filter(media, fn(mime) {
          case mime {
            "audio/" <> _ -> list.contains(info.input_modalities, "audio")
            "video/" <> _ -> list.contains(info.input_modalities, "video")
            _ -> False
          }
        })
      memo.put_for(media_read(), route, read, media_read_ms)
      read
    }
  }
}

fn media_read() -> memo.Memo(List(String)) {
  memo.new("runtime/media_read", decode.list(decode.string))
}

/// longer than a model can stay out of the catalog.
const media_read_ms = 604_800_000

/// admission keeps history within the clip budget, so for clips this trim is
/// only a backstop. it is what holds a request to the model's picture count.
fn readable_requests(
  upstream: extension.Upstream,
  ledger: store.Store,
) -> extension.Upstream {
  let limits = upstream.images
  let readable = fn(request: types.Request) {
    let input =
      request.input
      |> list.map(types.readable_input(limits, _))
      |> media_copies.apply(ledger, limits, _)
      |> types.within_request_budget(limits)
    types.Request(..request, input:)
  }
  extension.Upstream(
    ..upstream,
    stream: fn(request, on_event) {
      upstream.stream(readable(request), on_event)
    },
    // counting would send each clip again, which is why requests with clips skip it.
    count: option.map(upstream.count, fn(count) {
      fn(request: types.Request) {
        let carried =
          list.map(request.input, types.readable_input(limits, _))
          |> list.flat_map(fn(input) {
            case input {
              types.UserImage(_, images) | types.ToolOutput(_, _, images) ->
                images
              _ -> []
            }
          })
        case
          list.any(carried, fn(image) {
            types.media_kind(image) != types.Picture
          })
        {
          True ->
            Error(types.Unsupported("a request with clips is not counted"))
          False -> count(readable(request))
        }
      }
    }),
  )
}

/// before the budget trim, which readable_requests applies on send.
pub fn clips_held(
  runtime: Runtime,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> Int {
  media_copies.held(ledger(runtime), limits, inputs)
}

fn capacity(
  model: String,
  info: Option(extension.ModelInfo),
) -> Option(compaction.Capacity) {
  use tokens <- option.map(selection.window(model, info))
  case info {
    None -> compaction.Capacity(tokens, "compact-at")
    Some(info) -> catalog_capacity(info, tokens)
  }
}

fn catalog_capacity(
  info: extension.ModelInfo,
  tokens: Int,
) -> compaction.Capacity {
  let source = catalogued(info)
  let raised = selection.raised_window(info)
  let source = case raised == info.context_tokens {
    True -> source
    False -> source <> "; cap raised"
  }
  let source = case Some(tokens) == raised {
    True -> source
    False -> source <> "; compact-at"
  }
  compaction.Capacity(tokens, source)
}

/// Run the active strategy now, independent of its automatic threshold.
pub fn compact_history_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(types.Input),
) -> Result(List(types.Input), String) {
  prepare_view_scoped(
    runtime,
    prepared,
    model,
    source,
    None,
    instructions,
    summarize,
    synthetic_entries(prepared.id, history),
    True,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    None,
    compaction.no_lifecycle,
  )
  |> result.map(fn(prepared) { compaction.row_inputs(prepared.rows) })
}

/// Prepare one provider request and its strategy-neutral inspection facts.
/// `route` is the upstream `runtime.upstream` bound the request to: its
/// endpoint, catalog answer and image limits are what compaction weighs.
/// None is a caller with no route, whose model no catalog describes and
/// whose request takes any images.
pub fn prepare_view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(transcript.Entry),
  force: Bool,
  compacting: fn(compaction.ProgressUpdate) -> Nil,
  project: compaction.Project,
  replayable: fn() -> Bool,
  sizing: Option(compaction.Sizing),
  lifecycle: compaction.Lifecycle,
) -> Result(compaction.Prepared, String) {
  view_scoped(
    runtime,
    prepared,
    model,
    source,
    route,
    instructions,
    summarize,
    history,
    force,
    compacting,
    project,
    replayable,
    sizing,
    None,
    fn(strategy, layers, context, history) {
      compaction.prepare_with(strategy, layers, context, history, lifecycle)
    },
  )
}

/// The request the active strategy's saved state makes of `history`, the
/// way `prepare_view_scoped` would send it, except that it never compacts:
/// it writes nothing and calls no model. `sizing` is None for a caller with
/// no provider numbers, whose sizes are then all estimated. For a historical
/// request, `history_upper` also bounds reads of its canonical transcript.
pub fn project_view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  history: List(transcript.Entry),
  sizing: Option(compaction.Sizing),
  history_upper: Option(Int),
) -> Result(compaction.Prepared, String) {
  view_scoped(
    runtime,
    prepared,
    model,
    source,
    route,
    instructions,
    fn(_) { Error(compaction.Failed("a projection never summarizes")) },
    history,
    False,
    fn(_) { Nil },
    compaction.unprojected,
    fn() { False },
    sizing,
    history_upper,
    compaction.project,
  )
}

/// The seq from which the active strategy's requests read the transcript,
/// when it reads only from there; None when every request reads it whole.
/// Notes layers read the whole history, so a strategy under any has none.
pub fn history_horizon(
  runtime: Runtime,
  prepared: Prepared,
) -> Result(Option(Int), String) {
  use _ <- result.try(owned_by(runtime, prepared.owner))
  let enabled = composition.extensions(prepared.composition)
  case extension.compaction(enabled) {
    None -> Ok(None)
    Some(strategy) ->
      case strategy.notes && extension.notes(enabled) != [] {
        True -> Ok(None)
        False ->
          strategy.horizon(extension.unscoped(runtime.ledger), prepared.id)
      }
  }
}

fn canonical_prefix(
  ledger: store.Store,
  session: String,
  upper: Option(Int),
  users: Int,
) -> Result(List(compaction.Row), String) {
  let storage = extension.unscoped(ledger)
  use snapshot <- result.try(sdk_history.snapshot(storage, session))
  use acc <- result.try(
    sdk_history.fold_sources(
      storage,
      snapshot,
      0,
      option.unwrap(upper, snapshot.upper),
      #(users, []),
      fn(acc, row) {
        let #(remaining, entries) = acc
        let input = row.entry.input
        let entry = transcript.Entry(..row.entry, source: Some(row.source))
        case compaction.is_user(input), remaining {
          True, 0 -> transcript.Stop(acc)
          True, _ -> transcript.Continue(#(remaining - 1, [entry, ..entries]))
          False, _ -> transcript.Continue(#(remaining, [entry, ..entries]))
        }
      },
    ),
  )
  row.history(list.reverse(acc.1))
}

fn view_scoped(
  runtime: Runtime,
  prepared: Prepared,
  model: String,
  source: String,
  route: Option(extension.Upstream),
  instructions: String,
  summarize: fn(compaction.SummaryRequest) ->
    Result(compaction.Summary, compaction.SummaryError),
  history: List(transcript.Entry),
  force: Bool,
  compacting: fn(compaction.ProgressUpdate) -> Nil,
  project: compaction.Project,
  replayable: fn() -> Bool,
  sizing: Option(compaction.Sizing),
  history_upper: Option(Int),
  view: fn(
    compaction.Strategy,
    List(compaction.Notes),
    compaction.Context,
    List(compaction.Row),
  ) -> Result(compaction.Prepared, String),
) -> Result(compaction.Prepared, String) {
  use _ <- result.try(owned_by(runtime, prepared.owner))
  let enabled = composition.extensions(prepared.composition)
  let #(endpoint, info, images) = case route {
    Some(upstream) -> #(
      extension.clean_endpoint(upstream.endpoint),
      upstream.model_info,
      upstream.images,
    )
    None -> #(None, None, types.any_images)
  }
  use window <- result.try(session_configuration.context_window(
    runtime.ledger,
    prepared.id,
  ))
  use history <- result.try(row.history(history))
  case extension.compaction(enabled) {
    None if force -> Error("no compaction strategy is enabled")
    None -> Ok(compaction.Prepared(history, None, False, 0))
    Some(strategy) -> {
      let strategy =
        compaction.with_prompt_policy(strategy, prepared.compaction_policy)
      let context =
        compaction.Context(
          prepared.id,
          model,
          source,
          capacity(model, info),
          window,
          force,
          summarize,
          compaction.compose_prior(
            list.filter(extension.folds(enabled), fn(folds) {
              !list.contains(folds.owners, strategy.name)
            }),
            runtime.ledger,
            prepared.id,
            project,
          ),
          images,
          compacting,
          project,
          replayable,
          None,
          extension.unscoped(runtime.ledger),
          option.lazy_unwrap(sizing, fn() {
            compaction.estimated_sizing(
              clip_cost.route(option.unwrap(endpoint, ""), model, images),
              instructions,
              tools(prepared),
            )
          }),
          Some(canonical_prefix(runtime.ledger, prepared.id, history_upper, _)),
        )
      let layers = case strategy.notes {
        True -> extension.notes(enabled)
        False -> []
      }
      // A strategy that raises fails the turn the way one returning an error
      // does, naming itself, rather than killing the turn's process.
      albedo_protect.guarded(fn() { view(strategy, layers, context, history) })
      |> result.map_error(fn(error) {
        "compaction " <> strategy.name <> ": " <> error
      })
    }
  }
}

pub fn inventory(host: Runtime) -> session_catalog.Inventory {
  session_catalog.Inventory(
    ledger(host),
    base(host),
    installed(host),
    quarantined(host),
    base_defaults(host),
    followers(host),
    peers(host),
  )
}

/// Loaded sessions whose composition is behind their desired one. They are
/// observed a few at a time: observation runs on the owner's worker slots, so
/// a wider window would only queue calls until their timeouts ran out.
pub fn needs_reload(
  host: Runtime,
  home: String,
) -> Result(List(String), String) {
  loaded_sessions(host)
  |> list.sized_chunk(runtime_state.boot_slots - 1)
  |> list.try_fold([], fn(ids, window) {
    use observed <- result.try(observe_window(host, home, window))
    Ok(list.append(observed, ids))
  })
}

/// The ids in `window` that need a reload, observed concurrently.
fn observe_window(
  host: Runtime,
  home: String,
  window: List(String),
) -> Result(List(String), String) {
  let answers = process.new_subject()
  let tickets =
    list.map(window, fn(id) {
      let answer = fn(outcome) { process.send(answers, #(id, outcome)) }
      let reserved =
        admission.submit_subject(
          host.admission,
          admission.Observation,
          id,
          runtime_state.ObserveComposition(home, id, _),
          runtime_state.observe_call_ms,
          answer,
          fn(reason) { answer(Error(session_catalog.Failed(reason))) },
        )
      case reserved {
        Ok(_) -> reserved
        Error(refusal) -> {
          answer(Error(session_catalog.Failed(refusal_reason(refusal))))
          reserved
        }
      }
    })
  let outcome =
    list.try_fold(window, [], fn(ids, _) {
      case process.receive(answers, runtime_state.observe_timeout_ms) {
        Error(Nil) -> Error("runtime composition observation is unavailable")
        Ok(#(_, Error(session_catalog.SessionMissing))) -> Ok(ids)
        Ok(#(_, Error(failure))) -> Error(session_catalog.failure_text(failure))
        Ok(#(id, Ok(observed))) ->
          Ok(case observed.needs_reload {
            True -> [id, ..ids]
            False -> ids
          })
      }
    })
  case outcome {
    Error(_) ->
      list.filter_map(tickets, fn(ticket) { ticket })
      |> list.each(admission.cancel)
    Ok(_) -> Nil
  }
  outcome
}

/// A last-known spare check, not a reservation. A racing open may drain the pool.
pub fn spare_available(runtime: Runtime) -> Bool {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.SpareAvailable,
    1000,
    fn(_) { False },
  )
}

/// Whether kernels should be released now (live ones are near the memory
/// budget), answered through `answer` without waiting for the runtime.
pub fn when_pressed(runtime: Runtime, answer: fn(Bool) -> Nil) -> Nil {
  let _submitted =
    submit(
      runtime,
      admission.Observation,
      "",
      fn(reply) { runtime_state.WhenPressed(reply) },
      answer,
      fn(_) { False },
    )
  Nil
}

/// A released session is waking: keep spares warm for the wakes that follow.
pub fn want_spares(runtime: Runtime) -> Nil {
  admission.notice(runtime.admission, fn() { runtime_state.WantSpares })
}

fn spare_target() -> Int {
  albedo_env.lookup("ALBEDO_KERNEL_SPARES")
  |> option.unwrap("")
  |> int.parse
  |> result.map(int.clamp(_, 0, 32))
  |> result.unwrap(2)
}

/// Published live-cell and job count. Unknown observations retain the kernel.
pub fn live_work(session: Session) -> Result(Int, Nil) {
  python.live_work(session.kernel)
}

/// Whether the kernel reports holding more than its memory cap.
pub fn bloated(session: Session) -> Bool {
  python.bloated(session.kernel)
}

/// Compact reservation counters, read through the bounded observation lane.
pub fn admission_snapshot(runtime: Runtime) -> String {
  call(
    runtime,
    admission.Observation,
    "",
    runtime_state.AdmissionSnapshot,
    5000,
    fn(reason) {
      json.to_string(json.object([#("error", json.string(reason))]))
    },
  )
}
