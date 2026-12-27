//// Starting the runtime actor: opens the store, prepares the kernel's tables,
//// installs the extensions, and closes what it opened when a step fails.

import albedo/assembly/acp/acp_overlay
import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/generated/sql/runtime_sql
import albedo/kernel as python
import albedo/kernel/commands/base
import albedo/kernel/journal
import albedo/kernel/link
import albedo/platform/bus/bus
import albedo/platform/settings/core_settings
import albedo/records/storage/inbox
import albedo/runtime/admission
import albedo/runtime/handler
import albedo/runtime/services/core_store
import albedo/runtime/services/events as kernel_events
import albedo/runtime/shared
import albedo/runtime/state as runtime_state
import albedo_env
import albedo_env/log
import albedo_process
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/peers
import albedo_sdk/startup
import albedo_sdk/storage
import albedo_sdk/store
import gleam/dict
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/otp/actor
import gleam/result

/// Starts the actor over the store at `database`. The rest is what
/// `runtime.Options` takes from the runtime's surroundings.
pub fn run(
  database: String,
  config: extensions.Config,
  open_kernel: runtime_state.KernelOpener,
  spares: Int,
  now: fn() -> Int,
  start_spare: fn(Pid, List(String)) -> Result(python.Spare, python.Error),
) -> Result(runtime_state.Runtime, actor.StartError) {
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

/// Spares to keep warm: `ALBEDO_KERNEL_SPARES`, or 2 when unset.
pub fn spare_target() -> Int {
  albedo_env.lookup("ALBEDO_KERNEL_SPARES")
  |> option.unwrap("")
  |> int.parse
  |> result.map(int.clamp(_, 0, 32))
  |> result.unwrap(2)
}
