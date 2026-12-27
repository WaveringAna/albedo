# Harness runtime

The harness runtime owns the extension installation, ledger, session
compositions, and Python kernels used by the daemon. The daemon's
[session actor](sessions.md) coordinates turns with this runtime.

## Startup and ownership

[`runtime.start_with_config`](../apps/albedo/src/albedo/runtime.gleam) opens the
store, creates the [kernel's tables](kernel.md#ownership), installs extensions,
and starts the runtime actor. The initializer has a 60-second deadline. If
installation fails, it closes the store. The runtime can quarantine extensions
that fail installation, and it records and reports them.

A managed contribution may supply `published` to record small local changes when
its composition enters service. The
[runtime publication callback](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
receives the extension's storage handle bound to this session. The runtime calls
it after choosing the surviving composition and before it releases waiting
commands and kernel work. Rejected candidates receive no publication callback.
If a callback fails, the runtime reports the failure and leaves the accepted
composition in place.

A runtime session belongs to the store that created it. `execute` and `invoke`
reject a session owned by another runtime. The runtime exposes installed and
quarantined extensions and the underlying ledger through its public functions.

## Preparation and kernels

[`runtime.prepare_session_async`](../apps/albedo/src/albedo/runtime.gleam)
prepares a session composition without starting a kernel. `open_session_async`
requests a kernel and calls its response callback when startup succeeds or
fails. The synchronous `open_session` waits up to 180 seconds and returns
`python.Unavailable` on timeout. Both paths validate the session ID.

A boot worker opens the kernel through the runtime state's `open_kernel`
function, which is `kernels.open_with_spare` in the daemon.
[`runtime.start_with_options`](../apps/albedo/src/albedo/runtime.gleam) takes a
custom `open_kernel` function, a spare count, a spare starter, and a monotonic
clock instead of `runtime.default_options()`. A test can hold a boot, fail it,
or hand back a kernel of its own, as
[kernel_open_test](../apps/albedo/test/albedo/runtime/admission/kernel_open_test.gleam)
does. If a kernel finishes booting after every waiter gave up, the runtime stops
it immediately instead of keeping it.

`reattach_session` asks the runtime to recover a recorded kernel without
starting a replacement. A dead bridge handle does not prove the detached Python
process has stopped. The runtime drops that stale handle before attempting
reattachment, so callers can save the surviving namespace before cleanup.

### Session composition

Composing a session prepares each selected extension's managed contributions
with an `extension.Preparation` that
[`composition.prepare`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
builds and gates per extension. Along with the session and its storage handle,
`extension.Preparation` carries the host services injected by the runtime:

- the session's capability preferences, project files, and instructions
- the `hosts` and `worktrees`
  [capabilities](extensions.md#extension-capabilities)
- the worktree origins read by linked groups

`preparation.build_cached` builds the `worktrees` capability over the
selection's providers and every declared extension's followers, while the
kernel's routes receive a `worktrees` capability built over the composed
extensions' providers.

[`preparation.build_cached`](../apps/albedo/src/albedo/runtime/boot/preparation.gleam)
refreshes the project mirror once and shares that result with extensions and
prompt readers. For a recorded remote kernel, the refresh uses the helpers from
its run directory and can report failure without requesting a new environment.

Before and after composing, `preparation.build_cached` keys the session's inputs
with [`catalog.inputs`](../apps/albedo/src/albedo/runtime/catalog.gleam). Those
inputs include the saved choices and settings, the skill and instruction files,
and the link group of the session's workspace that extensions such as memory
read while they prepare. If the two keys differ, the preparation closes the
composition in its worker and fails with
`"composition inputs changed during preparation"`. Waiters receive that error,
and the session's next preparation reads the current inputs. If storage closes
while a worker is composing, the
[pinned prompt read](../apps/albedo/src/albedo/records/storage/sessions/session_prompts.gleam)
can return a store error. Preparation closes the unpublished composition before
settling that error.

The runtime does not retry preparation automatically, so repeated changes cannot
keep an open call waiting indefinitely because each preparation is one attempt.
Because of that, tests that share a home never save settings in it. See
[the shared home in `gleam test`](testing.md#the-shared-home-in-gleam-test).

Because the recheck compares inputs at two instants, it catches most changes
during a preparation rather than all of them. A change made after the second
read and before the runtime publishes the composition, or a change undone
between the two reads such as a link followed by an unlink, leaves the runtime
publishing the composition with the inputs it read. An already published
composition does not refresh when an input changes either. In either case, the
session reads the current inputs at its next open or reload. See
[linked workspaces](workspaces.md#linked-workspaces) for how a link change
reaches a loaded session.

`prepared` extracts the kernel-free composition, instructions, and context from
an open session. Prepared sessions keep references to the instruction fragments
from their extensions. The runtime joins the fragments when a caller reads the
prompt, so idle sessions can share the same instruction text. The runtime can
inspect commands from a prepared composition without opening a kernel. The
[session actor](sessions.md) decides when to request and release a kernel.

## Admission and worker lifetime

[`runtime/admission`](../apps/albedo/src/albedo/runtime/admission.gleam)
reserves producer storage before forwarding requests to the runtime mailbox. It
owns the row transitions, the owner process, and the reply relays. Producers
update ETS rows only by comparing and swapping the whole row, so admission takes
no lock and adds no process hop. Its
[thin bindings](../apps/albedo/src/albedo/runtime/albedo_runtime_admission.erl)
catch the `badarg` of a table that died with its owner and measure a capture's
heap and backing binaries. Keep new policy in the Gleam module.

Each runtime has separate lanes for preparation, observation, lifecycle waiters,
and control calls. Each lane admits at most 64 requesters. A producer's captured
arguments and failure callback must fit within a conservative 256 KiB
retained-byte budget, including backing binaries. Oversized requests and full
lanes return `PayloadTooLarge` or `Overloaded`. Async compatibility entrypoints
deliver those rejections as their existing unavailable or error outcome, and
invalid session IDs are rejected as invalid.

The four lanes allow at most 64 MiB of budgeted producer captures. That budget
is not a process RSS limit. Forwarding copies, computed results, published
compositions, kernels, and extension resources each have their own lifetimes. A
ticket identifies the runtime incarnation, request reference, and class, and its
reservation records the generation it joins. Deferred requests, command waiters,
observations, and retries retain that reservation rather than entering an
unbounded second queue. Per-producer request order survives forwarding.

`prepare_session_request` and `open_session_request` return cancellation
handles. `cancel_request_ticket` and requester death withdraw queued waiters. If
no other requester or required lifecycle action needs it, the runtime stops a
sole preparation worker, whereas remaining waiters keep shared preparation
alive. An already-running kernel launch finishes reporting its process identity
before a withdrawn generation is retired, because killing the launcher early can
lose cleanup authority.

Active cancellation holds its reservation until monitored settlement. Because
cancellation can race adoption, work already committed to publishing or
reconciling ownership finishes that transition. A reload already applying its
saved selection, upgrade, and accepted stop actions also settles ownership when
its requester stops waiting. At boot completion, the runtime queues deferred
lifecycle work before it sends replies to waiters, so a caller reopening the
session after its reply cannot overtake a queued restart. A deferred reload can
still be withdrawn before it saves or applies the selection. Cancellation does
not undo saved intent or stop external jobs independently of those existing
lifecycle operations.

A reservation has one terminal delivery gate shared by completion, cancellation,
and runtime death. Finite calls retire their reply aliases and withdraw on
timeout, while required reset and forget cleanup survives that withdrawal.
Session actors retain their preparation or kernel ticket and tag replies with a
local generation, so a late reply cannot settle a newer turn's request. See
[session cancellation](sessions.md#submissions-and-cancellation).

An ordinary public request moves through the `Phase` states in
[`admission/owner.gleam`](../apps/albedo/src/albedo/runtime/admission/owner.gleam)
using the row transitions and two-cell `atomics` gate in
[`admission.gleam`](../apps/albedo/src/albedo/runtime/admission.gleam) and
[`boot.gleam`](../apps/albedo/src/albedo/runtime/boot.gleam). Gate cell 1 allows
one terminal outcome (`1` delivered, `2` failed or cancelled), and gate cell 2
counts the producer plus any anchored cleanup intents so a `Retained` row frees
its lane slot only when cell 2 reaches `0`.

```mermaid
stateDiagram-v2
    [*] --> Reserved: submit swap
    Reserved --> Queued: activate
    Reserved --> Retained: owner stopped
    Queued --> Forwarded: owner forward
    Forwarded --> Running: worker started
    Queued --> Terminal: complete
    Forwarded --> Terminal: complete
    Running --> Terminal: complete
    Terminal --> Retained: release
    Reserved --> Cancelling: cancel or death
    Queued --> Cancelling: cancel or death
    Forwarded --> Cancelling: cancel or death
    Running --> Cancelling: cancel or death
    Cancelling --> CancellingNotified: notify_cancel
    Cancelling --> Retained: release
    CancellingNotified --> Retained: release
    Retained --> [*]: gate cell 2 is 0
```

Two non-public reservation kinds follow separate paths in
[`admission.gleam`](../apps/albedo/src/albedo/runtime/admission.gleam):

- `Background` recovery reservations (`admission.background`, `RecoverySlot`)
  start in `Background`, move to `Running` when `start_background` spawns the
  recovery worker, and delete their owned row directly when the worker finishes
  or exits.
- Owned cleanup (`admission.required`, `Owned` rows) and notice
  (`admission.notice`, `NoticeSlot`) tickets start in `Queued`, bypass
  `Retained`, and delete their row directly in `admission.release`, decrementing
  any anchored preparation's gate cell 2.

[`runtime/boot`](../apps/albedo/src/albedo/runtime/boot.gleam) schedules
preparation and observation across four workers, leaving one slot in each class
for the other. Kernel stops have two separate worker slots, and spare stops use
preparation slots. The scheduler preserves the oldest eligible request within
each class. Monitored `Work` tickets count active workers, including obsolete
generations. Results require acknowledgment, and worker exits run the existing
abandonment handlers. See [runtime metrics](metrics.md#runtime-pressure) for the
separate reservation and worker populations.

A composition observation never waits for its own session's preparation. A
remote session's preparation refreshes the project mirror over SSH, which can
wait on a slow host's first-visit bundle copy for longer than a session read's
deadline. Instead, the observation reads the existing mirror and the loaded
composition. If preparation publishes while the observation runs, the result is
superseded and retried so the read reports the newly loaded composition. Do not
gate observations on `preparing` again, because `GET /sessions/{id}` and the
reload sweep depend on non-blocking observation responses.

## Cleanup reservations

Before resource work starts, admission reserves one of 64 generation cleanup
credits. Publication releases the credit after responsibility for all new
resources transfers to retained owners. Publishing a reload candidate keeps its
credit until reconciliation finishes for the previous kernel's uncertain
outcome. A late result or abandoned kernel operation transfers its credit to
retirement, where successful cleanup releases it and failed cleanup retains both
its callback and its credit for an explicit later stop.

When cleanup credits are exhausted, admission refuses new resource work while
reads and stop workers can still run. That credit limit prevents repeated
cancellation from growing unpublished retirement work without bound. If a
preparation worker dies before returning resource handles, its credit stays
explicitly unconfirmed until runtime exit. Requester and computation tickets
still settle while that uncertain cleanup budget remains fenced.
`admission_snapshot` reports these credits, and the cleanup budget imposes no
new limit on published sessions or kernel memory.

Recorded-kernel recovery reserves one background producer before spawning, and
its reattach calls use ordinary admission. Command and reload-observation relays
also reserve before spawning.

Required async reset and forget intents have separate, resource-backed
reservations. An intent linked to an admitted preparation holds that
preparation's public slot until cleanup settles, even if its requester has
withdrawn. Equivalent intents coalesce within that preparation epoch, while
cleanup with no live preparation coalesces per retained resource and operation.
Epoch coalescing bounds pending epoch records by preparation slots while
preserving required cleanup for retained resources, so repeated preparation,
reset, and cancellation cannot recycle admission into an unbounded cleanup
queue.

Spare demand notifications coalesce, and quiet timers replace their predecessor.
A spare reserved by a boot worker is retired if that worker dies.

[`runtime/kernels`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
retains every pending stop generation for a session. A successful stop clears
only failures it undertook to reconcile. An unrelated late success cannot clear
another generation's failure fence. Cleanup failures keep concrete retry
callbacks when no published owner retains the resource. These are
runtime-lifetime records, not durable job survival. Extension preparation still
requires the project's owned-resource and idempotent-close contracts. See
[shared lifecycle rules](contributing.md#preserve-extension-lifecycle-boundaries)
and [admission measurements](perf.md#runtime-admission-measurements).

## Execution and tools

[`runtime.execute`](../apps/albedo/src/albedo/runtime.gleam) begins a journal
cell, executes saved Python code with the supplied timeout, and settles the cell
with its outcome. `runtime.execute` returns a journal failure separately from
the Python outcome.

`runtime.invoke` finds a tool in the session composition. An unknown tool or an
extension refusal becomes a failed tool output. An extension `Fatal` error ends
the invocation with an error. Image limits are passed to the tool context.
[Hooks](hooks.md) can observe or refuse calls.

## Lifecycle

[`runtime.delete_session`](../apps/albedo/src/albedo/runtime.gleam) asks the
runtime owner to delete a session and returns an error if the owner stops or
does not confirm within 30 seconds. The module also exposes asynchronous reset
and forget operations, kernel detach and resume operations, and extension reload
operations. Those runtime operations are distinct from deleting the daemon's
durable session record. See [sessions](sessions.md).

## Extension reload ownership

[`boot/reload.gleam`](../apps/albedo/src/albedo/runtime/boot/reload.gleam)
prepares and adopts a candidate composition before applying it to the kernel.
The runtime retains the candidate, previous session, and reply recipient in a
[`ReloadApplication`](../apps/albedo/src/albedo/runtime/state.gleam) through its
queued or monitored work. The worker borrows these handles and closes neither
composition.

The worker reports a typed
[`ReloadOutcome`](../apps/albedo/src/albedo/runtime/state.gleam) with five
variants: `RoutesRebound` (unchanged Python modules rebound in place),
`KernelReplaced` (new kernel swapped in), `KernelAbsent` (no live kernel),
`ReloadRejected` (reported error), or `ReloadUncertain` (worker exited without
reporting through the admission monitor, or cleanup credits were exhausted).
Both worker results and exits reach `reload.settle`, which validates the session
generation before deciding publication, retention, or reconciliation.

Successful application (`RoutesRebound`, `KernelReplaced`, or `KernelAbsent`)
installs the candidate, retires the old composition, and releases the generation
cleanup credit. `ReloadRejected` closes the candidate and retains the previous
session only if `surviving` confirms its kernel is alive and not stopped.
`ReloadUncertain` publishes the adopted candidate as the loaded composition and
queues
[`kernels.reconcile_generation`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
while keeping the generation credit. Do not restore the previous routes when the
worker may already have changed them. If reconciliation or retirement cannot
confirm termination,
[`kernels.stopped`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
records a [`FailedStop`](../apps/albedo/src/albedo/runtime/state.gleam) with its
retry callback and retained credit, fencing later opens and reloads in
[`handler.gleam`](../apps/albedo/src/albedo/runtime/handler.gleam). An unrelated
older stop succeeding clears only the failures in its own `reconciles` list, so
a newer `FailedStop` stays fenced until an explicit stop reconciles it.

```mermaid
stateDiagram-v2
    [*] --> ReloadApplication: adopt candidate
    ReloadApplication --> RoutesRebound: rebind ok
    ReloadApplication --> KernelReplaced: upgrade ok
    ReloadApplication --> KernelAbsent: no live kernel
    ReloadApplication --> ReloadRejected: worker error
    ReloadApplication --> ReloadUncertain: worker exit or budget full
    RoutesRebound --> [*]: publish and release credit
    KernelReplaced --> [*]: publish and release credit
    KernelAbsent --> [*]: publish and release credit
    ReloadRejected --> [*]: close candidate and check survivor
    ReloadUncertain --> Reconciling: publish candidate and stop previous
    Reconciling --> [*]: stop ok and release credit
    Reconciling --> FailedStop: stop unconfirmed
    FailedStop --> FailedStop: unrelated stop ok
    FailedStop --> [*]: explicit stop reconciles failure
```

A result for an obsolete generation queues its resources for retirement rather
than publishing them. If the runtime dies before acknowledging a result, the
reporting worker cleans up the orphaned application. Keep slow kernel cleanup in
[`kernels.reconcile` and `retire`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
so the actor stays responsive.

The existing `Origin` and `handed_out` contract in
[`state.gleam`](../apps/albedo/src/albedo/runtime/state.gleam) governs
first-handoff namespace notices. Settlement preserves that origin for the caller
and retains the handed-out session for later opens. Notice publication remains
in
[`session_namespace.adopt`](../apps/albedo/src/albedo/session/history/session_namespace.gleam).

## Clocks

Use [`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam), a
[workspace package](workspace-packages.md), for Gleam clock access. Use
`system_ms` or `system_seconds` for stored timestamps and `monotonic_ms` for
elapsed time and deadlines. The
[`albedo_clock` lint rule](../tools/lint/src/albedo_lint/rules/ownership/clock.gleam)
checks this boundary. See
[runtime-helper guidance](contributing.md#reuse-runtime-helpers) for timer and
deadline rules.

A test daemon can run its timers faster. `albedo_clock.delay_ms` divides a
timer's delay by the VM's scale, and `send_after` and `sleep` go through it. The
package reads no environment variables directly. Instead,
[`albedo.main`](../apps/albedo/src/albedo.gleam) reads `ALBEDO_TEST_TIME_SCALE`
and calls `albedo_clock.set_scale` after a standby's handover applies the CLI's
environment and before the daemon or a storage command starts. A unit test or an
inspection calls `set_scale` itself, and restores the previous scale when it is
done. Clock readings are never scaled.

## Host resources

[`sdk/host_resources`](../packages/albedo_sdk/src/albedo_sdk/host_resources.gleam)
holds what the host lends the SDK outside any session. That record provides
`assets` (albedo's `priv` directory), two launch policies for Python scripts,
and `trusted_roots` (the CA roots that albedo's TLS clients verify against):

- `open_python` starts `assets/python/<script>` under the kernel interpreter, in
  the script's directory, with the daemon's trusted environment.
- `open_kernel_script` starts a script of the kernel's own Python tree under the
  daemon's interpreter with the cleaned environment that one-shot helpers get.

Each launch takes a `PythonScript` containing the script, the process label
(`albedo-<label>`), variables added to the policy's environment, and port
settings. The calling process owns the port. A failing launch returns
`LaunchFailed` with its reason, such as `python3 not found on PATH`.

[`host_install`](../apps/albedo/src/albedo/lifecycle/host_install.gleam) builds
the host resources record, resolving a checkout's `priv` link to its target
once, and installs it with `albedo_process/pinned`. The record captures only
that directory, and each launch reads the environment when it runs.
`trusted_roots` comes from core's
[`trust.cacerts`](../apps/albedo/src/albedo/platform/network/trust.gleam), which
filters the CA roots albedo blocks out of OTP's store. The trust policy stays in
core, along with the blocked roots, the bundle named by albedo's environment,
and the filtered PEM written under albedo's home for the programs it starts.

[`sdk/priv`](../packages/albedo_sdk/src/albedo_sdk/priv.gleam), whose `shipped`
function names a shipped file only once a `priv` directory exists, and
[`sdk/helper`](../packages/albedo_sdk/src/albedo_sdk/helper.gleam) both read
through `host_resources`. Through them, the renderer, the usage feed, MCP's
stdio launcher, the artifacts bridge, the shipped tables, skills and
instructions, and the kernel's tree read shipped assets. Discord's bots start
through `open_python`, and
[`network_context.connection_options`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
reads `trusted_roots` each time a connection opens.

Before installation, `assets` is `None`, `priv.directory` returns an error, a
launch returns `NotInstalled`, and `trusted_roots` is empty, so an HTTPS
connection fails its certificate check instead of trusting roots albedo omits.
No reader crashes, because each behaves as it would in a build without a `priv`
directory. Every entry point that runs albedo code reading host resources must
therefore install them first:

| Entry point                                                                         | Installs                                       | Order                                                                                                                                           |
| ----------------------------------------------------------------------------------- | ---------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| [`albedo.main`](../apps/albedo/src/albedo.gleam) (the daemon, a standby, `storage`) | `host_install.install()`, first                | Before a standby's `standby.load_code` reads the module manifests, and before `boot_code.prepare` points the code path at its snapshot.         |
| A standby's handover                                                                | Nothing more                                   | The VM installed before it waited, and the daemon after the handover reuses the record, whose launches read the handed-over environment.        |
| [Root test runner](../apps/albedo/test/albedo_test.gleam)                           | `host_install.install()`, first in `main`      | Before the renderer check and any test.                                                                                                         |
| Sealing VMs (`build_identity.seal_build`)                                           | Nothing                                        | Building extension declarations reads no host resource, which [`host_resources_test.py`](../test/harness/daemon/host_resources_test.py) checks. |
| Helper VMs a test starts on built beams                                             | Nothing, unless the code under test reads them | The storage maintenance helper, job window probe, and offline-transport probe read none. Any new helper that reads them installs first.         |
| The Python zygote and kernels                                                       | Not a VM                                       | The daemon's launcher, which has the resources, starts them.                                                                                    |

The record holds host behavior, so it is the one process-wide registration of
callbacks the SDK reads. It is installed once and never changes, and a session
or a request reaches everything else through a context.

## Unicode scalar limits

Use
[`scalars.length`, `take`, `drop`, and `tail`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam)
for scalar-bounded names and previews. These functions scan UTF-8 and copy
retained slices. Do not build a list for the entire input merely to truncate it.
The
[`albedo_text_scalars` rule](../tools/lint/src/albedo_lint/rules/quality/text_scalars.gleam)
checks uses of the prohibited alternatives.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [Extensions](extensions.md)
- [The detached kernel](kernel.md)
- [API architecture](../docs/http-api-architecture.md) (how runtime application
  relates to persisted intent)
- [Daemon lifecycle](../docs/daemon-lifecycle.md) (process attachment and native
  service ownership)
