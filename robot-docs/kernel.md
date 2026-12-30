# The detached kernel

A session's Python kernel runs cells in a process separate from the daemon. The
daemon opens or reattaches to it through
[`kernel.open`](../apps/albedo/src/albedo/kernel.gleam). The Python entry point
is [`albedo_kernel.py`](../python/albedo_kernel.py), which starts
[`albedo_cells.main`](../python/runtime/cells/albedo_cells.py). Kernel namespace
snapshots are described in [Python kernel state](kernel-state.md).

## Kernel Python environment

The [kernel project](../python/pyproject.toml) declares the Python version and
package requirements. Its [lockfile](../python/uv.lock) pins their resolution.
Outside Nix, run `uv sync --locked --project python` from the checkout root
after pulling changes to the project or lockfile. Local launches use the
absolute interpreter in `ALBEDO_KERNEL_PYTHON` when set, then the kernel
project's `.venv/bin/python` when present, otherwise `python3` on `PATH`.
Packaged launches set the interpreter. The
[Nix development shell](../nix/devShells.nix) defaults to its built kernel
environment.
[Local launch selection](../apps/albedo/src/albedo/platform/host/python_tree.gleam)
also supplies the interpreter for the kernel's local helpers. It rejects the
checkout virtual environment when its recorded Python version is below the
project minimum. Run the sync command to rebuild that environment. The daemon
does not update it on startup.

The project owns every package a cell may rely on, including `dill`, Pydantic v2
(`pydantic>=2,<3`, along with `pydantic-core`, `annotated-types`,
`typing-extensions`, and `typing-inspection`), and `jsonschema` (with
`referencing`, `rpds-py`, `attrs`, and `jsonschema-specifications`), so agent
cells can `import pydantic` and use `BaseModel`, validation, and serialization
without installing anything or relying on host site-packages. The `mcp` binding
checks tool results against their output schemas with `jsonschema`, in a helper
process
([`albedo_schema_check.py`](../python/runtime/services/albedo_schema_check.py))
the kernel starts with its own interpreter. Do not add a cell dependency
anywhere else or vendor it. Instead, change `python/pyproject.toml`, re-lock
with `uv lock --project python`, and let both launch paths pick it up.

The [Nix package](../python/package.nix) builds the same locked set as a virtual
environment (with Python 3.15) and exposes its wheels as `testWheels` for
offline loopback SSH tests. The Python floor is 3.15, using the pinned `dill`
source build until a release with Python 3.15 support lands.

[SSH staging](../python/albedo_ssh.py) selects the remote host's Python when it
meets the project's minimum. When no explicit interpreter is requested, it
checks `python3` on `PATH`, `/run/current-system/sw/bin/python3`,
`/nix/var/nix/profiles/default/bin/python3`, and on NixOS hosts without
`python3` on `PATH` any matching `/nix/store/*-python3-3.*/bin/python3`. To
prepare a new environment, Albedo
[fetches the latest stable `uv` release](../python/runtime/process/albedo_uv.py)
for the target platform. The [SSH helper](../python/albedo_ssh.py) probes and
installs the remote executable with the same host aliases and connection options
as the environment probe. The release downloader never imports the SSH script,
which the daemon runs as `__main__`. If no usable host interpreter is found,
NixOS hosts try realizing `nixpkgs#python3` with `nix` or `nix-build` first
(avoiding `stub-ld` failures on generic Linux builds), and otherwise the remote
`uv` installs Python at the project's minimum major and minor version.

[Environment preparation](../python/runtime/process/albedo_remote_env.py) runs
`uv sync --locked` for either interpreter, and its startup check requires
`dill`, `jsonschema`, and `pydantic` to load from the prepared environment so a
stale or partly installed environment is rebuilt rather than reused. A prepared
environment can be reused without checking for a newer `uv`. See
[Remote kernels](../docs/remote-kernels.md) for host requirements. Real-cell
coverage for the bundled Pydantic lives in
[`python_test.py`](../e2e/scenarios/runtime/python_test.py) locally and in
[`remote_kernels_test.py`](../extensions/remote/e2e/remote_kernels_test.py) over
SSH, and both assert that the import resolves inside the kernel interpreter's
prefix.

## Read retained output

[`output.read(id, offset=0, limit=4000)`](../python/runtime/cells/albedo_cell_tools.py)
pages retained cell or job output.
[`job.read(offset=0, limit=4000)`](../python/runtime/cells/albedo_output.py)
with an explicit limit uses the same paging rules. Each page is an awaitable
string. Pass its `next_offset` back as `offset` rather than adding `limit`. A
page can stop short of the byte limit to leave a UTF-8 character intact. An
unchanged offset means no further bytes are available yet. If the writer is
still running, retry from that offset when more output arrives.

Use a positive limit of at least four bytes to fit any UTF-8 character. A page
can read up to 64 KiB and raises if the requested bytes are no longer retained.
Pages ignore invalid UTF-8 bytes. Use `job.save(path)` for the original job
output bytes when the completed output is fully retained. Files in
`$ALBEDO_HOME/output` are deleted after 14 days, or up to a day later.

## Ownership

The kernel and its model-facing feature are core harness code under
[`apps/albedo/src/albedo/kernel`](../apps/albedo/src/albedo/kernel). Python is
not an extension. Every session runs a kernel and composes the
[harness base](extensions.md#the-harness-base), which provides the `python`
tool, the `cells`, `user_shell_output`, and `session` host routes, the `/kernel`
command and its client bindings, and the remote-place context. No extension
selection removes them, so every extension may rely on the kernel and its
bindings. The kernel tables' transfer declaration is core's too.

The runtime owns the kernel's storage. Before it installs extensions,
[`runtime.start_with_config`](../apps/albedo/src/albedo/runtime.gleam) creates
the cell journal tables (`cells`, `cell_traces`) and then the
[link](../apps/albedo/src/albedo/kernel/link.gleam) tables. It then records
kernels that an earlier daemon left in this home's run directories. A failed
reconciliation is reported and does not stop the daemon. `runtime.cleaners` puts
the link cleanup before the extensions' cleanups when a session is deleted. The
`cell_images` and `cell_packing` upgrades are described in
[storage migrations](migrations.md#startup-order).

### Core modules

The modules in `apps/albedo/src/albedo/kernel` divide the work as follows:

- [`kernel`](../apps/albedo/src/albedo/kernel.gleam) opens, executes, upgrades,
  and snapshots kernels, and reports their jobs and liveness.
- [`kernel/link`](../apps/albedo/src/albedo/kernel/link.gleam) keeps kernel
  records, the outbox, the host-call ledger, and staged kernels.
- [`kernel/journal`](../apps/albedo/src/albedo/kernel/journal.gleam) owns the
  cell journal, storing saved sources, outcomes, and traces.
  [`cell_codec`](../apps/albedo/src/albedo/kernel/cell_codec.gleam) uses
  Erlang's compressed term encoding when output and value total at least 4 KiB
  and the outcome has no images. Image records stay uncompressed because the
  [`cells_images` index](../apps/albedo/src/albedo/kernel/journal/sql/create_journal_tables.sql)
  matches `stored_data` in the payload. Large sources use `source_frame` when
  compression saves space. Journal reads restore the source before recovery,
  listing or repair.
- [`cell_output`](../apps/albedo/src/albedo/kernel/execution/cell_output.gleam)
  shares image-free output of at least 512 bytes with a committed tool result
  only when its session, cell id and output match. The journal keeps the other
  outcome fields. A read checks the id and SHA-256 before restoring the output.
  A move shifts `output_seq` with the transcript. Before a rewrite or rewind,
  [triggers](../apps/albedo/src/albedo/kernel/migrations/cell_packing/sql/install_links.sql)
  preserve the original result in `output_copy` and clear the link. Deleting the
  session removes its cells first.
- [`kernel/cell_storage`](../apps/albedo/src/albedo/kernel/cell_storage.gleam)
  owns the journal reads for storage accounting, deletion, and transfer image
  references. Transfer checks for the cell table once per export.
- [`kernel/result_view`](../apps/albedo/src/albedo/kernel/execution/result_view.gleam)
  renders a stored cell result for a model request. `request_entries` returns
  the views it rendered, keyed by call ID, timestamp, and stored size, and
  reuses the ones a caller passes back so a turn parses each result once.
- [`kernel/tool`](../apps/albedo/src/albedo/kernel/execution/tool.gleam) names
  the cell tool. Core matches calls against `tool.name` for binding rewrites,
  progress, repetition, and the composed instructions. Do not spell the name as
  a literal in core.
- [`kernel/base`](../apps/albedo/src/albedo/kernel/commands/base.gleam)
  assembles the harness base that `composition.compose` puts ahead of every
  selection. Its owner name stays `python` for client command IDs and saved
  selections.
- [`kernel/python_tool`](../apps/albedo/src/albedo/kernel/commands/python_tool.gleam)
  owns the `python` tool schema, instructions, journaled call execution, and
  interrupted-call recovery. When it offers a repair for a cell that started, it
  suggests compiling the replacement with `check=True` first, which neither
  saves nor executes a cell. Check relevant external state as well as the trace
  before replaying, because traces can omit effects. Cell source showing
  token-stream corruption is elided from replay before a model sees it again.
  [`sdk/python_repair`](../packages/albedo_sdk/src/albedo_sdk/python_repair.gleam)
  owns the verdict and note, the loop applies it (`preparation.replay_repair`)
  to the projected history and returned calls, and
  [`replay.rewrite_tool_input`](../packages/albedo_model/src/albedo_model/replay.gleam)
  rewrites calls across every protocol, including Bedrock Converse blocks, while
  leaving every other item unchanged.
- [`kernel/cells`](../apps/albedo/src/albedo/kernel/commands/cells.gleam) serves
  the `cells` and `session` host routes. `session.state` returns the path of the
  session's saved namespace, or null for a session without one.
- [`kernel/kernel_command`](../apps/albedo/src/albedo/kernel/execution/kernel_command.gleam)
  declares `/kernel` and its client bindings.
- [`kernel/place`](../apps/albedo/src/albedo/kernel/execution/place.gleam) tells
  the model where a remote session's kernel runs. Remote kernels reach their
  host through core's [`ssh`](../apps/albedo/src/albedo/workspace/ssh.gleam),
  which returns the SDK's
  [`sdk/hosts`](../packages/albedo_sdk/src/albedo_sdk/hosts.gleam) values.
  Extensions reach hosts only through the `hosts`
  [capability](extensions.md#extension-capabilities).
- [`kernel/transfer`](../apps/albedo/src/albedo/kernel/transfer.gleam) declares
  the kernel tables for session transfer. `transfer/transfer.adapters` lists it
  after the core adapter. Its owner name `python` and its table versions are on
  the wire, so peers of any version stage its segments. Do not rename them.
- [`kernel/jobs`](../apps/albedo/src/albedo/kernel/commands/jobs.gleam) and
  [`kernel/resources`](../apps/albedo/src/albedo/kernel/resources.gleam) serve
  job observation and recorded process ownership to the run and agents
  extensions, through the `kernel_jobs` and `kernel_resources`
  [capabilities](extensions.md#extension-capabilities) they build.
  [`kernel/events`](../apps/albedo/src/albedo/runtime/services/events.gleam)
  builds the `kernel_events` capability: posting an unsolicited `event` frame
  ([`kernel/wire`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam)) to a
  session's kernel, reached through the session actor's `KernelEnsure`. The
  ensure boots a kernel when the session keeps none and refuses a session that
  is ending, so a poster outside a turn gets a kernel rather than an idle
  session's missing handle. The frame is persisted in the kernel's outbox like
  any other, so a reattach resends it and the kernel's sequence dedup drops the
  repeat; a handler that must report something does so with an ordinary host
  call, whose call ledger makes it exactly-once. The types those capabilities
  carry are in
  [`sdk/kernel`](../packages/albedo_sdk/src/albedo_sdk/kernel.gleam). Event
  payloads remain typed `json.Json` through the SDK, runtime, and driver;
  [`kernel/wire`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam) converts
  them to JSON text only when encoding the socket frame.
- [`kernel/cell_codec`](../apps/albedo/src/albedo/kernel/cell_codec.gleam)
  encodes the stored form of a cell's outcome and trace. It reads every shape
  earlier daemons wrote.
- [`kernel/job_window`](../apps/albedo/src/albedo/kernel/execution/job_window.gleam)
  pages a released kernel's saved job output for the run routes.
- [`kernel/driver`](../apps/albedo/src/albedo/kernel/driver.gleam) defines the
  kernel state and caller API and handles frames, host replies and the outbox.
  The [owner](../apps/albedo/src/albedo/kernel/driver/owner.gleam) runs the
  loop, manages timers and cleans up.
- [`kernel/frame`](../apps/albedo/src/albedo/kernel/protocol/frame.gleam) reads
  each frame the kernel sends into a typed `Kind` once, in `driver.read_wire`,
  and names the asks the driver sends. Match on `Kind`, not on the frame's
  `type` text.
  [`kernel/cell_status`](../apps/albedo/src/albedo/kernel/protocol/cell_status.gleam)
  defines how a cell ended and its wire spelling. Because the journal stores its
  constructor atoms, do not rename them.
- [`kernel/supervision`](../apps/albedo/src/albedo/kernel/process/supervision.gleam)
  runs checked process stops, recorded stops, and run-directory discovery.
- [`kernel/spare`](../apps/albedo/src/albedo/kernel/process/spare.gleam) owns
  spare custodians and the zygote.
- [`kernel/launch`](../apps/albedo/src/albedo/kernel/process/launch.gleam) picks
  a spare, the zygote, or a cold start, and holds the cold launcher and the
  socket relay.
- [`kernel/native`](../apps/albedo/src/albedo/kernel/process/native.gleam) binds
  the ports, local sockets, and OTP calls those owners share.
- [`kernel/recovery`](../apps/albedo/src/albedo/kernel/process/recovery.gleam),
  [`kernel/termination`](../apps/albedo/src/albedo/kernel/process/termination.gleam),
  and [`kernel/wedge`](../apps/albedo/src/albedo/kernel/process/wedge.gleam)
  hold policy that the driver calls.
- [`kernel/wire`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam) decodes
  and frames the link's messages.
- [`kernel/process_probe`](../apps/albedo/src/albedo/kernel/process/process_probe.gleam)
  reads a local kernel's process state and CPU time.
- [`kernel/python_tree`](../apps/albedo/src/albedo/platform/host/python_tree.gleam)
  finds the Python tree a kernel starts from and saves the trees that booted.
- [`kernel/environment`](../apps/albedo/src/albedo/platform/host/environment.gleam)
  builds the environment of every program the daemon starts for a kernel or a
  model tool, and reads the kernel's grace.
- [`kernel/signal_helper`](../apps/albedo/src/albedo/kernel/process/signal_helper.gleam)
  keeps one shared signal helper process running while stops keep coming.

Do not move kernel runtime code back into an extension, and do not add kernel
housekeeping as extension plugins.

### Plugin imports and WebSocket limits

[`albedo_cells.main`](../python/runtime/cells/albedo_cells.py) imports the
plugin modules with the kernel's own directory first on `sys.path`, then
replaces that entry with the workspace. A submodule loaded on first use, as
[the browser package](../python/albedo_plugins/browser/__init__.py) loads its
own, can import a top-level `albedo_*` module only if startup already loaded it.
[The browser package](../python/albedo_plugins/browser/__init__.py) loads
[the shared WebSocket client](../python/runtime/services/albedo_ws.py) and
[hook decorators](../python/runtime/wire/albedo_hook.py) at startup. Its lazy
submodules import those bindings through the browser package. Do not put the
kernel's directory back on `sys.path` to fix a missing module, because a
workspace file would then shadow it.
[kernel_lazy_imports_test.py](../test/harness/kernel/kernel_lazy_imports_test.py)
imports every plugin module, then each plugin package's submodules after that
switch.

The shared WebSocket client counts data fragments toward the message size limit.
Close, ping, and pong frames have a separate 125-byte payload limit. The HTTP
upgrade can read header lines up to at least 64 KiB, even when the message limit
is smaller. The client closes the socket even if the peer disconnects while the
close frame drains. A send on a closing socket raises `ConnectionClosed` before
writing, so a tunnel can tell that the request never left.

## Execution and results

[`kernel.execute` and `execute_saved`](../apps/albedo/src/albedo/kernel.gleam)
send code and a deadline to the kernel. Code is limited to 1 MiB and the timeout
to 1 through 3,600,000 milliseconds. An outcome has an ID, status, text output,
value, truncation flag, images, image errors, and an optional duration. Its
images hold what `show_media` (or its alias `show_image`) attached, pictures and
[audio and video clips](media.md) alike. Status is `ok`, `error`, `interrupted`,
or `backgrounded`.

The interface also reports `Unavailable`, `Busy`, `Lost`, `Invalid`, and
`Detached` errors. `Detached` means a cell exceeded its deadline while the
kernel was unreachable. The cell continues there and its result is journaled
when the kernel returns. A caller must not assume that retrying a detached cell
has no side effects.

## Memory cap

[Each sweep](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
budgets an eighth of available memory for the kernel pool, at least 256 MiB. It
adds idle kernels’ resident memory back before dividing, so keeping one does not
shrink the budget.
[On Linux](../apps/albedo/src/albedo/platform/host/host_memory.gleam) the
tighter limit wins: `MemAvailable` or the bytes left under any cgroup v2
`memory.max`. The daemon counts clean inactive files as available, subtracting
`file_dirty` and `file_writeback` from `inactive_file`. On macOS it counts free,
inactive and speculative pages. Set `ALBEDO_KERNEL_BUDGET_MB` for a fixed
budget. Zero always means pressure.

During a turn,
[the session](../apps/albedo/src/albedo/session/turns/session_kernel_ops.gleam)
keeps its kernel while it waits for the model. Under memory pressure it can
release an idle kernel after three seconds. The next tool call restores it.

[`albedo_memory`](../python/runtime/cells/albedo_memory.py) reads
`ALBEDO_KERNEL_MEMORY_BYTES`, which defaults to 128 MiB. On Linux, its preferred
measurement sums `RssAnon`, `RssShmem`, and `VmSwap` from `/proc/self/status`.
This counts resident anonymous and shared memory plus private anonymous swap. It
excludes swapped shared memory and resident regular-file mappings. When the
split counters are missing or unreadable, it falls back to the resident set in
`/proc/self/statm`. Darwin uses `ri_phys_footprint` through libproc. The
[Linux status-field definitions](https://docs.kernel.org/filesystems/proc.html)
describe which mappings each counter includes.

[`MemoryGuard.run`](../python/runtime/cells/albedo_cell_memory.py) samples while
cells run, at 100 ms intervals. It interrupts cells that pass their threshold
and tries to stop their worker threads. If an interrupt lands during a namespace
deletion, the kernel defers its signal on the deadline thread while the same
cell is active. This lets the deletion finish without swallowing the interrupt
as a name error. Sampling can overshoot the cap. A cell that starts above it
gets 8 MiB of cleanup slack so it can release retained objects.
[`albedo_spill.relieve`](../python/runtime/cells/albedo_spill.py) can move large
namespace values to disk and replace them with `Paged` handles when memory
remains high.

[`albedo_spill.near_cap`](../python/runtime/cells/albedo_spill.py) adds a note
to the output of a cell that ends with the footprint at 80% of the cap or more.
The note names up to three values of at least 1 MiB and, for 100 or more
variables, the most common types. It gives a cutoff for variables unused for 30
cells and a [cleanup command](kernel-state.md#live-variables) when any qualify.
A cell that starts at or above that mark gets the note only after another 8 MiB
of growth. A cell the cap interrupted, or one whose values moved to disk, gets
those notes instead. The note is written when the cell ends, so it helps a later
cell. A single cell that grows from below the mark to the cap gets only the
interrupt.

For files larger than the cap, read at most an eighth of the cap at a time (16
MiB by default). `albedo_memory.enforce` also limits allocations above the
starting size. By default it allows another 384 MiB under `RLIMIT_DATA` on Linux
and 768 MiB under `RLIMIT_AS` on Darwin. Reserved thread stacks count toward
this limit even when their pages are unused. An explicit cap sets the allowance
to 1.5 times that cap on Linux and 3 times on Darwin. The kernel installs that
limit after its plugins have loaded, so the baseline matches the loaded kernel.
Because imports brought in by a plugin or the first frame grow the address
space, measuring the limit before loading them would leave a cell no room for
its own allocations on top.

Thread interruption is best-effort. A thread blocked in a C call receives the
exception only when that call returns, and a thread can catch `BaseException`.
Under allocation pressure, thread startup can fail before reporting that it
started, leaving `Thread.start()` waiting. Start worker threads before beginning
a deliberately allocation-heavy workload.

[`albedo_memory.stop_cell_threads`](../python/runtime/cells/albedo_memory.py)
first cancels the tasks queued behind each `ThreadPoolExecutor` worker that runs
cell code, then raises the exception. It leaves the pool open. The order matters
because a worker whose task is stopped takes the next queued task. It does not
cancel the queue of the event loop's default executor, because the kernel's own
`asyncio.to_thread` calls wait there.

One second after a memory interrupt, the guard also shuts down the sockets that
the remaining threads wait on. It does this on each sample while the process is
over its cap and threads still run cell code.
[`albedo_memory.unblock_cell_threads`](../python/runtime/cells/albedo_memory.py)
looks for sockets in each thread's three innermost frames, so a blocked read
returns and the exception lands. The guard does this work because the cell's own
thread can be waiting for its pool, as it does when leaving
`with ThreadPoolExecutor()`. The interrupted cell's output reports how many
tasks were cancelled and how many sockets were shut down.

Keep these limits when changing it:

- Do not shut down a thread's sockets twice. A thread that blocks again took new
  work from a pool this code cannot empty, and ending that call would start the
  work after it.
- Do not shut down the kernel link's descriptors.
- Only sockets are ended. A thread blocked on a lock, a sleep, or a child
  process still waits for its call to return.

This code reads CPython internals: the `work_queue` and `executor_reference`
locals of `concurrent.futures.thread._worker`, and `_sock` attributes. Run the
[kernel memory tests](../test/harness/cells/kernel_memory_test.py) before
changing the supported Python version, and the
[release tests](../test/harness/kernel/quiescence_test.py): the release check
reads `_work_queue`, `_idle_semaphore` and `_threads` of the pool behind
`asyncio.to_thread`.

The kernel itself starts no thread per cell. Each cell's deadline and background
timers run as alarms on the two threads that
[`albedo_alarms`](../python/runtime/cells/albedo_alarms.py) starts with the
kernel, so a cell that leaves the process at its limit cannot stop the next cell
from starting. Deadlines have their own thread because a background alarm writes
to the daemon and can block while an attached daemon is not reading, and no
deadline may wait behind that write.

[`MemoryGuard._stop_threads`](../python/runtime/cells/albedo_cell_memory.py) can
leave a worker to the guard after one second if the process is back under its
cap. If workers remain after five seconds and keep the process over its cap, the
foreground cell requests a kernel restart. That happens only for threads the
socket shutdown above cannot reach.

Before it asks,
[`MemoryGuard._save_for_restart`](../python/runtime/cells/albedo_cell_memory.py)
saves the namespace. It gets the session's state path from the daemon through
the `session.state` host route and writes a snapshot there. The replacement then
restores the variables the old kernel held, subject to the
[saved-state limits](kernel-state.md). If the route or the save fails, the
replacement restores the previous checkpoint. The cell's output says which of
the two happened, and names the variables the save skipped. Check side effects
before rerunning a cell, because current objects and background jobs do not
survive replacement.

A backgrounded cell does not request a restart, so nothing is saved for it. Its
output says the kernel stays past its cap.

## Process jobs

Use
[`run(program, *args, cwd=..., env=...)`](../python/bindings/execution/albedo_plugins/run.py)
for external programs. It starts a job immediately and returns a handle. Pass
arguments separately and use `cwd` for the working directory. `run()` resolves
relative paths in `cwd` against the kernel’s directory at the call. A later
`os.chdir()` does not move the job. For captured text,
`await run("git", "status").text()` waits for completion and checks the exit
status.

The [cell guard](../python/runtime/process/albedo_shell.py) refuses direct
process launches even without a process binding. The run binding registers its
[shell translator](../python/bindings/execution/albedo_plugins/run_shell.py)
during setup. It suggests `run()` calls for simple shell commands. It falls back
to general `run()` guidance when a pipeline has a missing command or when nested
shell commands or multiple directory changes would make it lose the working
directory.

When a job runs `ssh` with a remote command, the
[ssh parser](../python/bindings/execution/albedo_plugins/run_shell.py) prints a
one-line hint once per destination naming the
[remote](../python/bindings/execution/albedo_plugins/remote.py) binding's
`remote.connect()` call that keeps one connection. Tunnels, control calls, and
kernels without the remote binding print nothing.

Bind a job before awaiting it when later calls need its handle. Start
independent jobs before waiting for their results. Read bounded previews with
`job.tail` or use the output-read interface for larger results. Do not treat a
preview as complete output. The job and capture implementations are in
[run.py](../python/bindings/execution/albedo_plugins/run.py) and
[albedo_capture.py](../python/runtime/cells/albedo_capture.py).

Concurrent stops of a local job share one cleanup attempt. Once the process
group is gone, later stops return the recorded signals and outcome. A group that
survived cleanup remains available for another stop.

Attach `run(...).pipe(...)` in one expression to stream from the start. This
holds for `rem.run` too. A method called on a pending remote reference in the
same step travels in that call's `invoke` frame as its `then` list. The remote
kernel makes the chained calls right after the call they follow, with no await
between them, so the pipe is attached before the job's output is read. A pipe
sent in its own frame could arrive after the job had already written 1 MiB, and
a later pipe can replay only the output still in memory (at most 1 MiB, separate
from disk retention).

If the complete output is retained, use `saved_path = await job.save(path)`
after the job finishes and pass the filename to a program on the same host. To
stream that saved file into another job, start with
`run("cat", "--", saved_path).pipe(...)` locally or `rem.run` on the remote
host.

Piping jobs with `run(...).pipe(...)` or `stdin=job` carries the upstream job's
stdout only, as a shell `|` does; each job's own output still joins stderr to
stdout. Piping leaves `await job`, `job.exit_code`, and
`await job.text(check=True)` scoped to the last stage. Use
`await job.stage_outcomes()` on the final handle to wait for every stage and get
a list from the first producer to the last reader. Each entry contains `id`,
`command`, `exit_code` (`None` if unavailable), and `timed_out`. The summary
reports nonzero exits and timeouts without raising for them, and cancelling the
wait does not stop the pipeline.

`stage_outcomes()` also works for `rem.run` with a live remote kernel. Kernel
release does not preserve stage history, so restored job handles cannot report
it. A pipeline passed as one shell command to degraded `rem.shell` is opaque and
has no per-stage report.

The [live output reader](../python/runtime/cells/albedo_output.py) can page
across a retained prefix and the recent tail when they touch or overlap. A
request that crosses a gap between them fails because part of the page is
unavailable.

[`kernel/jobs`](../apps/albedo/src/albedo/kernel/commands/jobs.gleam) owns live
and saved job observations, and its `capability` is the `kernel_jobs` record the
run extension's service reads them through. A failed live read falls back to the
saved book only when it is unavailable and the kernel is dead. Missing output or
a rejected request does not trigger that fallback.
[`kernel/resources`](../apps/albedo/src/albedo/kernel/resources.gleam) provides
recorded kernel-process attribution to the agents extension as the
`kernel_resources` capability.

Cells that outlast the foreground timeout (`status=backgrounded`) also appear in
job observations (`running_jobs`, `/jobs`, and `/jobs/recent`) with
`kind: "cell"` and their title comment or first line. Through the job-output
route, they expose their live output and up to 16,384 characters of `source`
without withdrawing their completion notice, and callers can stop them through
the job-stop route. Live `run` jobs started inside a still-running backgrounded
cell carry `parent_id` naming that cell and promote to top-level if they outlive
it. `live_job_count` counts top-level items.

`rem.run` jobs join the job book through the
[remote plugin](../python/bindings/execution/albedo_plugins/remote.py). Each
open remote kernel answers its own book over the SSH channel. Degraded SSH
command-mode jobs list from this kernel, keeping as many finished ones as local
`run` does. A host that does not answer within 3 seconds lists only the jobs its
start frames named, and reading one of its jobs fails as unavailable. Watching
jobs does not count as using the connection, so it never delays the idle close.
A closed connection's finished jobs leave the book.

## Unresponsive kernels

While a connected kernel has work, the
[driver](../apps/albedo/src/albedo/kernel/driver/owner.gleam) checks it every 5
seconds. Work means a cell someone waits for, cells the kernel reported live,
backgrounded cells, or a hello still owed after a daemon restart. A
[probe tick](../apps/albedo/src/albedo/kernel/driver/driver_probes.gleam) sends
`{"ping": n}` only when no ping is outstanding. The link's reader thread
responds with `{"pong": n}` whenever it can take the GIL. An unanswered tick is
not another ping (see [probe metrics](metrics.md#kernel-probes)). After three
unanswered ticks,
[`wedge.classify`](../apps/albedo/src/albedo/kernel/process/wedge.gleam) judges
the process from two samples that
[`process_probe`](../apps/albedo/src/albedo/kernel/process/process_probe.gleam)
reads:

- `asleep` means under a twentieth of the window on the CPU.
- `spinning` means more CPU than that.
- `stopped` means stopped by a signal, or a zombie.
- `gone` means the process no longer exists.
- `unresponsive` means a remote kernel, or a process that could not be read.

A verdict goes to the log once. It ends nothing by itself, because native code
holding the GIL can still return. A cell's deadline ends the kernel. A kernel
with no waited-for or backgrounded cell that is `asleep` or `stopped` is ended
after the idle limit, `ALBEDO_IDLE_SECONDS` clamped to between 1 second and a
week, 600 seconds by default. When a waited-for cell passes
`ALBEDO_CELL_BACKGROUND_SECONDS` (60 seconds by default), the driver returns a
backgrounded result with the verdict in its output.

A backgrounded cell's deadline is kept by the driver too, because the kernel's
own timer thread cannot run while native code holds the GIL. Ten seconds past
the deadline the driver interrupts the cell. A cell the driver answered as
backgrounded itself gets no such grace. If the cell still runs two seconds after
the interrupt, the driver ends the kernel and its jobs. The next cell starts a
fresh kernel and restores the variables last saved to disk. For a matching
Python writer, those names are available immediately but their values load on
first use. See [lazy namespace restore](kernel-state.md#restore-and-trust).

## Session layer

### Sequence numbering and outbox

[`link.gleam`](../apps/albedo/src/albedo/kernel/link.gleam) stores a session's
kernel record, unacknowledged frames, and host-call ledger. Reattachment resends
pending frames. The ledger distinguishes a fresh call, an answered call, and a
call started by an earlier daemon whose effects are unknown. The latter is not
evidence that the call had no effect.

The [driver](../apps/albedo/src/albedo/kernel/driver.gleam) tracks received
frames separately from the frames it can acknowledge. Until it answers a host
call, even an unrelated reply or reattach can acknowledge only frames before
that call. Otherwise a crash after the effect but before the reply would leave
the kernel waiting for a call it can no longer resend.

The kernel drops a daemon frame whose sequence number it has already seen, so a
restarted daemon must number on from the last frame the kernel could have
received. The record keeps that number for every frame sent, including the reply
to `cells.started`, which is not saved because the kernel resends that call and
the host replies to it again. Do not send a sequenced frame without recording
its number. A restarted daemon that numbered its next cell's `execute` below it
would have that cell dropped as a repeat and left running.

A record an older daemon wrote can still lag because it did not count those
replies. Because the kernel's hello message says what it has seen, the driver
writes no sequenced frame until the kernel greets. A frame numbered meanwhile,
such as a cell sent while an attach could not reach a remote kernel, waits in
the outbox, and the reply to `cells.started` is saved there too.

At the hello, if a lagging record numbered any waiting frames at or below what
the kernel has seen, the driver renumbers them all in order past that count with
`Link.renumber`, then sends every frame the kernel has not seen. Renumbering
commits the frames, reply claims, and last sent sequence together, and a failed
renumber rolls back those changes so the frames stay available for the next
attach.

Writing such a frame before the hello could cause the kernel to drop it, or to
process it once under its first number and again under its new one. The shutdown
request is the only exception, because nothing follows it and it goes out
immediately.

The [driver](../apps/albedo/src/albedo/kernel/driver.gleam) marks a connection
linked after it reads the outbox and sends the pending frames in order. If
renumbering or the read fails, the driver closes the connection and retries
under the existing local attempt limit or remote grace deadline. Once the outbox
is readable, the next hello replays frames above the kernel's acknowledgment. A
hello from an incompatible protocol takes the stale-kernel path and discards the
old frames.

The outbox retains at most 2,048 frames and 67,108,864 bytes per kernel, and
drops the oldest frames past either limit. A dropped frame can be the reply to a
host call. When the kernel sends that call again, the ledger reads it as
answered with its reply dropped, and the driver fails the call with an `unknown`
outcome instead of running the call twice or leaving the cell waiting forever.

### Message encoding and depth limits

The daemon reads frames with OTP's `json`, which refuses `NaN`, the infinities,
and the escape of a lone surrogate, and it abandons a kernel whose frame it
cannot read. [`albedo_link`](../python/runtime/process/albedo_link.py) therefore
refuses `NaN` and the infinities in any frame. It refuses a lone surrogate in a
host `call`, whose arguments name what the call acts on, so the call fails in
the cell. Text another frame only shows, such as a file-change trace naming a
path decoded with `surrogateescape`, crosses with each lone surrogate replaced
by U+FFFD.

A remote call's result is a value, so
[`albedo_values`](../python/runtime/wire/albedo_values.py) carries non-finite
floats and strings holding lone surrogates as markers, allowing the caller to
read them back exactly. A plain dict whose keys a JSON object cannot hold, or
whose key set reads as a marker, crosses as its key and value pairs. That
encoding holds for both results and arguments sent by a remote call.

A remote call's reply is one frame of at most 8 MiB. Its value may take up to 7
MiB as encoded JSON, and the rest holds the envelope and a job's mirrored state.
A larger value is refused with `RemoteValueError`. JSON escapes a control byte
to six bytes, so a job's whole read, at most 1 MiB, stays under the ceiling and
reads the same remotely as locally.

A host call's reply nests at most 512 levels of arrays and objects, counting the
reply's own `{"ok", ...}` object. `wire.reply` in
[`wire.gleam`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam) owns that
limit as `max_reply_depth`. Although the daemon splices the host's reply text
into the `reply` frame unparsed, the kernel's `json.loads` recurses once per
level and fails near 1,000. `albedo_link.read_frame` would refuse such a frame
as invalid and detach the session, causing the daemon to resend the
unacknowledged reply on every reattach so the call would never end.

Before sending a reply, the daemon therefore scans the reply's bracket depth
outside strings. A deeper reply goes out as a failed reply with code `too_deep`,
so the kernel's call raises and the link stays up.

The 512-level limit leaves room for the frame's own levels and the reader's
stack. It is far above the 32 levels that
[`albedo_values`](../python/runtime/wire/albedo_values.py) encodes for a value
crossing a kernel connection, which is a separate limit governing values encoded
by a kernel rather than plain JSON returned by a host. The reply is the only
daemon frame that carries host data unparsed, because other frames are built
from typed fields with fixed depth.

### Clip and binary frames

A frame is at most 8 MiB, which fits a cell's base64 pictures. A clip attached
by `show_media` crosses in raw `blob` frames instead, with each part at most 4
MiB, sent right before the frame that names it (a result, the `cells.finish`
call that journals one, or a claim's `done`). Such a frame is a binary packet
with a zero byte and the envelope's length ahead of the envelope and the bytes.
The result lists the clip among its images as `{"clip": digest}`, with the `fps`
a video asks for ([frame rates](media.md#frame-rates)).

[`kernel/blobs`](../apps/albedo/src/albedo/kernel/protocol/blobs.gleam) holds
the parts in the driver, up to 64 MiB of them, and inserts the clip's base64
when the result arrives. The kernel keeps the clips it sent last, at most 64
MiB, under `clips` in its run directory, and sends a kept clip's parts again
ahead of a claim's `done`, a result it replays for a resent `execute`, and a
`cells.finish` it sends again. A daemon restart that lost parts the kernel had
seen acknowledged therefore costs a finished cell nothing.

A clip whose parts did not all arrive becomes an image error that the model
reads. That happens when newer clips pushed it out of what the kernel keeps, or
when the outbox dropped its parts while detached and the result arrives replayed
rather than claimed. The bridge copies the packets unread, and the hello,
snapshot, and shutdown messages are unchanged. The database record also
identifies the daemon home that owns the kernel, so a daemon using a copied
database does not claim another daemon's processes.

### Daemon-held cell media

Some host routes already have the bytes on the daemon. They use
`host.Context.stage_media` under the `CellMedia` capability to save them for an
unfinished cell in that session. The kernel receives only a receipt and media
metadata to check its cell's limits. Its result names the receipt in `images`.
The driver resolves it for that cell beside the ordinary image and clip entries,
before the result goes through media validation and provider fitting.

[`cell_media`](../apps/albedo/src/albedo/kernel/protocol/cell_media.gleam)
bounds pending bytes per session and checks the cell on every stage and read. An
image over the image limit is scaled down with `albedo-render` first, and any
other file over its limit is refused. The journal clears pending bytes when it
commits the final result. Unclaimed receipts expire after two hours and stay on
the source daemon during a session move. Finished cell media moves with the
result. A missing or expired receipt costs that attachment, not the rest of the
cell output. See
[Discord media](../extensions/discord/README.md#media-previews).

## Checked messages

[`albedo_protocol.py`](../python/runtime/wire/albedo_protocol.py) owns the
dictionary shape of every frame at the kernel and remote boundaries. Its
`TypedDict` classes are the contract producers and consumers use, and
`parse_incoming` (kernel requests) and `parse_remote` (remote replies and
events) validate an untrusted frame against that contract with strict
standard-library checks on `type` before it reaches an event loop. Numbers are
not booleans, booleans are not integers, and strings are never coerced. Unknown
fields are kept, because frames such as `done` and job views carry payloads
their types only partly describe.

After changing a daemon request in `Incoming`, run
`python3 test/checks/generate.py kernel` in `nix develop`.
[The generator](../test/checks/codegen/kernel.py) derives the marked
constructors and encoder branches in
[`wire.gleam`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam) from those
same classes. Classify new tags in the generator. Replies and interrupts keep
their handwritten encoders. The daemon supplies every `execute` setting except
`cell_metrics_v1`, which it sends only as `true` on opt-in. It sends `null` for
absent `turn`, `max_fps` and `hook_scope.names`, but omits absent
`job_read.offset` and `restore.originals`. The kernel accepts an omitted `turn`
from older daemons. Run the
[kernel frame contract](testing.md#cross-language-contracts) to check both
readers.

The checks are read from the `TypedDict` classes themselves. Each class in the
`Incoming` and `RemoteMessage` unions is compiled once, keyed by its `type`,
into one check per declared field, so a field added to a class is checked
without a second table. `_checker` compiles `str`, `int`, `float`, `bool`,
`None`, `object`, `Literal`, lists, string-keyed dicts, unions and nested
`TypedDict` classes. Any other field type raises `TypeError` when the module is
imported, so add its case to `_checker` with the field.

The compiling happens at import, in the zygote before it freezes its heap, so a
forked kernel checks frames with objects on pages it shares with the zygote. Do
not make it lazy: compiling in each kernel calls `typing.get_type_hints` there,
and the `typing` objects it touches copy their shared pages into every forked
kernel, which the pool scenario's [`kernel_forked_anon`](../perf/budgets.toml)
gate measures.

Three relationships need a check beside the shape:

- An `invoke` target names exactly one handle or pending call.
- Each call in an `invoke` frame's `then` list follows the frame's own call or
  an earlier chained call.
- An `invoked` result carries its error when it failed and a value or handle
  when it succeeded.

Validation imports no third-party package, so importing the module and
validating a kernel's first frame in the kernel, spare, and zygote bootstraps do
not pay for Pydantic's import or schema build. Pydantic stays bundled in the
kernel environment for cells that import it, not for this wire. Do not route
wire validation through Pydantic again without measuring the kernel
anonymous-memory budgets in [performance budgets](../perf/budgets.toml).

Validation errors name fields only, so an error string never echoes cell source
or a token from the frame it refused. The host-only helpers that reattach to a
kernel (the bridge, signal, gather, and relay helpers) import only the standard
library, so they still run on a host's bare `python3` when no prepared
environment or recorded launch survives, whereas a current kernel itself always
runs from the managed environment.

Strict validation checks `execute.snapshots` as a boolean rather than accepting
any truthy value to enable trace snapshots. Invalid-frame cases are covered by
[`protocol_test.py`](../test/harness/kernel/protocol_test.py), because E2E tests
send only valid frames.

Use [`undiffed()`](../python/runtime/cells/albedo_trace.py) for internal writes.
It skips snapshots and preserves activities.
[Capture](../python/runtime/cells/albedo_capture.py) uses it to create spill
files. The [kernel](../python/runtime/cells/albedo_cells.py) uses it when
sending frames and clips and saving checkpoints, including job sidecars. An
explicit `job.save(path)` into a diffable destination still counts as an edit.
Reserve `unobserved()` for work that should leave no trace.

Importing a module is not one of a cell's activities. Python's import system
opens each module's source, bytecode and directory itself, and the trace skips
what it opens. A cell that opens such a file itself still records the read.

With metrics on, [selected host calls](metrics.md#one-call-in-a-finished-cell)
can add temporary session-local timings to `cells.trace`. These ride beside the
public trace on the wire and are not saved in the journal. A timeout does not
cancel a remote effect. Inspect external state before repeating a write.

A cell's trace records a diff for each file it changed, up to sixteen changes. A
new file that cannot be snapshotted (binary, unreadable, or past 128 KiB) earns
no diff entry. This does not remove activities such as reads of that file.
Overwriting an existing file in that state still reports `unavailable`. The
cases are covered by
[`trace_snapshots_test.py`](../test/harness/cells/trace_snapshots_test.py).

## Opening and replacing kernels

[`open_inner`](../apps/albedo/src/albedo/kernel.gleam) reconciles the session's
staged record and tries to reattach before starting a fresh kernel. The
[kernel link](../apps/albedo/src/albedo/kernel/link.gleam) creates fresh
identities and looks up staged records by session. Boot can open a store before
its staging table exists, and daemon startup recovery reads all staged records.

For a recorded remote kernel, [the SSH helper](../python/albedo_ssh.py) reads
the bundle and interpreter that
[the starting bridge](../python/albedo_bridge.py) saved in the run directory.
For older records without those paths, it looks for an already uploaded helper
and an existing prepared interpreter or the host's Python 3.15 or newer. Remote
turn admission lets the recorded kernel reconnect even if a probe cannot prepare
a new environment. On Linux hosts the SSH helper also stages a static
`albedo-render` at `~/.albedo-remote/bin/albedo-render` for the view plugin. It
hashes the binary in chunks. On a cache miss it sends the file directly or
compresses it into a temporary file before upload.

The driver compares the reattached kernel's build with the daemon's Python tree.
Replacing an older build prepares the new remote environment before starting the
replacement. If preparation fails, the existing kernel stays available with its
namespace and jobs.

For a local fresh boot, if the current Python tree fails to start, it can try
the last tree that booted successfully, after recorded cleanup of the failed
launch succeeds. A remote kernel uses a staged bundle and does not have that
local fallback. Opening with a spare also requires spare cleanup to succeed.

[`python_tree`](../apps/albedo/src/albedo/platform/host/python_tree.gleam) owns
the saved trees under `kernel-bundles` in the home. Each fresh local kernel that
starts cleanly from the daemon's tree saves a copy, and saving prunes all but
the newest four besides the one just saved. A kernel booting from a saved copy
first claims it with a file under `kernel-bundles/claims`.

The claim lasts until the daemon confirms the kernel and its jobs are gone and
removes the run directory
([`supervision.remove_run_dir`](../apps/albedo/src/albedo/kernel/process/supervision.gleam)).
The kernel's own exit does not release the claim, because `run` jobs use the
copy's shims and can outlive the kernel, and a kernel whose cleanup is never
confirmed keeps its copy.

Pruning spares every claimed copy. Claims and pruning hold the same lock, so a
boot either claims a copy before pruning reads the claims or finds the copy gone
and fails. Do not delete or hand out saved trees anywhere else, because a
fallen-back kernel still imports plugin modules and runs job shims from its copy
after startup.

[`upgrade`](../apps/albedo/src/albedo/kernel.gleam) snapshots the old namespace,
starts a replacement, and restores state before retiring the old kernel and its
jobs. The returned `Carried` information records what survived and what did not.
Not every Python object or running job survives. Once the session is idle and
has no live kernel, its [saved variables expire](kernel-state.md#state-expiry)
by default 14 days after the last assistant reply, not 14 days after the
upgrade.

[`runtime/kernels.gleam`](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
owns runtime operations for opening, staging, upgrading, stopping, and
reconciling kernels. The Python interface exposes job inspection, interruption,
stopping, and liveness operations in
[`kernel.gleam`](../apps/albedo/src/albedo/kernel.gleam).

## The restart log

One line in `daemon.log` records every kernel stop or restart, wherever it was
decided:

```
kernel: restart session=<id> instance=<old>-><new> cause=<cause> uptime=<s> rss_peak=? at=<ISO-8601 UTC>
```

[`kernel/restart_log.gleam`](../apps/albedo/src/albedo/kernel/process/restart_log.gleam)
owns the cause names and the line. `instance` names the kernel that ended and
the one replacing it, `?` for either when it is unknown, and `uptime` is the
seconds the driver served the kernel, `?` when no one kept them. `rss_peak` is
always `?`. Although the maintenance sweep samples live kernel resident sizes,
the daemon keeps no peak of them, so nothing invents a value here. `at` is the
wall time, which the daemon's other log lines mostly lack.

`cause` is one of:

| cause                         | written where                                                                                 |
| ----------------------------- | --------------------------------------------------------------------------------------------- |
| `budget`                      | the sweep, or a resting kernel let go early because memory ran low or it passed its own cap   |
| `signal:SIGTERM` and siblings | the kernel's own `kernel.log` names the signal it died on                                     |
| `exit:<status>`               | the driver's port saw a status, and no signal explains it                                     |
| `startup_failed`              | a boot failed before the kernel served, with no status                                        |
| `upgrade`                     | the daemon swapped a stale kernel for one on the current bundle                               |
| `cap_exceeded`                | cell threads outlived the memory cap that interrupted the cell                                |
| `unresponsive`                | a wedged kernel, or a cell that outlived its deadline                                         |
| `idle`                        | the session's rest timer let an idle kernel go with its namespace saved                       |
| `user`                        | a person's `/kernel restart`, close, delete, workspace move, or foreign-workspace replacement |
| `unknown`                     | nothing the daemon saw says why                                                               |

`unknown` is reserved for paths that genuinely cannot report a cause, such as a
connection that carried garbage, an owner that ended without a stop, a remote
kernel whose grace expired on its own host, or a port exit with no status. Any
path that has an exit status or a death note records that cause instead, so
`unknown` stays rare.

## Lifecycle owners

### Launchers and the kernel driver

[`launch.gleam`](../apps/albedo/src/albedo/kernel/process/launch.gleam) selects
reserved-spare adoption, current-tree zygote use, and cold fallback. It also
decides whether the zygote runs, reads a spare's readiness line, and holds the
cold launcher and the socket relay.
[`spare.gleam`](../apps/albedo/src/albedo/kernel/process/spare.gleam) owns spare
custodians and the zygote. The
[driver](../apps/albedo/src/albedo/kernel/driver.gleam) owns protocol state,
acknowledgments, job ownership, and checked cleanup. These owners do not
introduce a second pool.

The driver is one Gleam process per kernel, addressed by its pid. Callers send
it a typed `Request` on the subject `driver.requests` names, and its own timers,
host-call workers, and the launcher send it a `Tick` on the subject
`driver.ticks` names. Cell, stop, backstop, and reattach timers carry the
identity of the request or connection they belong to, and the driver ignores a
tick whose identity is no longer current.

Probe and acknowledgement ticks are coalesced with a flag, so at most one is
pending at a time. Because the relay speaks like a bridge port, the driver
selects one connection's messages the same way for either. The driver keeps its
last observation in a protected ETS table, which `observation`, `job_count`,
`live_work`, `os_pid`, and `bloated` read without waiting on it.

The driver calls Gleam policy for each decision and encoding:
[`wire.gleam`](../apps/albedo/src/albedo/kernel/protocol/wire.gleam) for link
messages, [`wedge.gleam`](../apps/albedo/src/albedo/kernel/process/wedge.gleam)
and
[`process_probe.gleam`](../apps/albedo/src/albedo/kernel/process/process_probe.gleam)
for liveness verdicts, and `recovery.gleam` and `termination.gleam` below.
[`native.gleam`](../apps/albedo/src/albedo/kernel/process/native.gleam) holds
the typed bindings for ports, local `gen_tcp` sockets in active mode, logging,
and process labels. Put new policy in a Gleam policy module, and keep the
bindings in `native.gleam` thin.

Test support under `apps/albedo/test/albedo/kernel` builds a driver state with
`driver.detached`, runs it with `owner.serve`, and calls `handle_frame`,
`host_reply`, and `owner.record_lost` directly. The driver reads time, arms its
timers, and samples its kernel's process through the state's `Clock`
(`driver.real_clock` in the daemon). `owner.step` handles one `Message` the way
the loop does and returns `Continue(state)` or `Halt`, so a test can deliver
each request, frame, and tick itself, and the loop also calls `arm_probe` before
it waits.

A test that stands in as the kernel's relay, with `conn: Some(Relay(self))`,
receives the frames the driver writes as `launch.Command` messages.
[driver_model_test](../apps/albedo/test/albedo/kernel/driver_model_test.gleam)
replays generated cell lifecycles this way against a model. The `e2e` probes
under `e2e` read the driver's mailbox for its `Stop` and `Rebind` requests, so
update them when those request shapes change.

[kernel_owner_support.py](../test/harness/kernel_owner_support.py) starts a real
kernel process over stdio with no daemon and speaks the owner frames to it.
`Kernel.execute` runs a cell, replies to its host calls, and returns the `done`
frame. Test kernel-side behavior there, such as memory caps, spills, paged
values, jobs, and the cell API, as
[kernel_memory_test.py](../test/harness/cells/kernel_memory_test.py) does. Keep
an end-to-end scenario only for behavior that crosses the daemon, such as
replacement, release, reattach, and where a detached kernel writes under
`ALBEDO_HOME`.

A launcher reaching EOF permits a socket connection attempt, with protocol
readiness and runtime publication happening afterward. Request cancellation
withdraws its waiter while runtime reconciliation retains responsibility for the
launch, and a late ready kernel is retired. The cold launcher still waits for
EOF before its relay handles owner-death messages, so monitor installation does
not guarantee cleanup of a launcher permanently blocked before EOF.

### Recovery and termination

[`recovery.gleam`](../apps/albedo/src/albedo/kernel/process/recovery.gleam) owns
attachment decisions, retry backoff, remote grace, and retry-token checks, while
the driver retains timers and connection identities. A broken transport alone
does not prove kernel death, and local process evidence distinguishes a busy
kernel from a stopped or absent process. Repeated connection failures do not
extend an already established remote grace deadline.

Replay and host-call uncertainty stay with the driver and session link.
`recovery.gleam` also bounds the cell claims a turn's opening waits on after a
crash. Every claim shares the deadline that `open_claims` set, and a claim
answered after that deadline journals the ended cell it carries unless the cell
was backgrounded.

[`termination.gleam`](../apps/albedo/src/albedo/kernel/process/termination.gleam)
interprets checked process-group results. Each requested label needs exactly one
confirmation, and every reported group must be gone before cleanup succeeds. The
driver keeps collecting late job ownership during shutdown. A shutdown request
goes to the kernel even when the session link cannot record it. When the owner
dies, its store can no longer record frames, and the kernel still needs the
request to run its plugin cleanup callbacks before the driver signals what
remains. Cleanup that started after the owner died still reports
`kernel ownership cleanup was not confirmed`, because only the owner can forget
the kernel's record.

[`albedo_signal.py`](../python/albedo_signal.py) checks process identities and
groups and performs the termination ladder. A local stop sends its request to
the helper kept running by
[`signal_helper.gleam`](../apps/albedo/src/albedo/kernel/process/signal_helper.gleam).
That helper exits after a minute without requests, and is killed when a request
outlives its wait with nothing else in flight. When no helper can start,
[`supervision.gleam`](../apps/albedo/src/albedo/kernel/process/supervision.gleam)
runs a one-shot helper. A remote kernel's helper runs on its host over SSH.

A malformed verdict or diagnostic from the helper counts as an unconfirmed
target. Incomplete confirmation or failed record forgetting retains cleanup
ownership for another stop. Runtime failed-stop fencing and cleanup credits
remain with [the runtime owner](runtime.md#admission-and-worker-lifetime).

A spare handle retains its checked process identity and cleanup callback after
custodian death. A handle-local completion marker distinguishes acknowledged
adoption or cleanup from disappearance. Failed adoption cleanup keeps the
custodian available for stop, and a dead custodian's handle can retry checked
cleanup. An uncertain direct zygote fork cannot trigger cold fallback. Before
adoption, that fork reports its identity to the driver for startup cleanup and
records it through the session link.

## Idle remote visits

A [handoff](agent-sessions.md#giving-a-visit-to-a-child) replaces the visit's
stdio channel with the ordinary detached socket in the same process. Only the
supervisor's inherited socket can request that change: the paired companion's,
or the staged bridge an SSH command runs, which publishes a promotion socket of
its own under `~/.albedo-remote/visits/` and leaves a promoted kernel running
when it exits. [The kernel](../python/runtime/cells/albedo_cells.py) closes the
old channel before serving the new one. It waits for the owner-change hooks to
refresh `agents.self` before accepting cells. An ordinary reattach does not
change the owner or rerun those hooks.

The [`remote` plugin](../python/bindings/execution/albedo_plugins/remote.py)
closes a visiting `remote.connect()` channel after an hour without calls,
pending or unsent requests, running remote jobs, or live remote references. Set
`ALBEDO_REMOTE_IDLE_SECONDS` to change this interval, clamped to one second
through one week. A live reference keeps remote browser pages and other remote
objects alive. Local browser and desktop sessions are unchanged. Closing a Colab
SSH channel does not stop its VM.

A closed connection saves as a small handle containing its target and closure
reason. Using a restored handle raises `RemoteError` with that reason and asks
for `remote.connect()` again. Once the channel's tasks and descriptors are gone,
the existing idle-release rules can save and end the local kernel. A daemon
restart reattaches published kernels, so their detached grace is not a second
idle deadline. `reap_orphans` handles abandoned ownership records, not these
published, reattached kernels.

## Fresh spare kernels

The [runtime kernel owner](../apps/albedo/src/albedo/runtime/boot/kernels.gleam)
handles opens that use a spare. [albedo_spare.py](../python/albedo_spare.py)
implements the Python spare path. Keep adoption and cleanup in those owners
rather than adding another pool in daemon handlers. See
[extension lifecycle guidance](contributing.md#preserve-extension-lifecycle-boundaries).

A spare imports some plugin modules before adoption, so the adopting session
only calls their `setup`. The runtime computes that list once at startup with
[`selection.preload_modules`](../apps/albedo/src/albedo/assembly/composition/selection.gleam):
the modules that the harness base and the built-in default extensions declare in
static plugins or `PythonPreloadPlugin` hints, plus `hook`. The hint imports a
module without running its setup. Editor MCP uses it to preload the binding
before the runtime knows which servers the editor will supply. It passes the
list to `albedo_spare.py` and `albedo_zygote.py` as a JSON argument. The
[layout](../python/albedo_layout.py) adds the shipped runtime roots at boot. The
spare resolves each name with `albedo_api.plugin_module`, the resolver session
loading uses, so bare (`mcp`) and qualified (`albedo_plugins.mcp`) spellings
both preload. The reserved `hook` name resolves to
[`albedo_hook`](../python/runtime/wire/albedo_hook.py). Do not keep a module
list in Python. A module outside the list loads at adoption, before the
workspace enters `sys.path`, like a cold kernel's modules. Users' default
changes are left out, so every spare and the one zygote import the same list for
the daemon's life.

The kernel imports the
[standard-library modules exposed to cells](../python/runtime/cells/albedo_cell_compile.py)
and the
[memory cap's `resource` module](../python/runtime/cells/albedo_memory.py)
before the zygote forks. Every adopted kernel uses these modules and can share
the imported pages. Each session still gets its own builtins dictionary.

Preloading the bindings leaves subprocess pipes, remote references, the SSH
probe executor and the browser WebSocket client lazy. The kernel creates its
remote invocation table on the first request that uses it. The shipped runtime
directories stay ahead of the workspace so these imports still resolve after
adoption.

The list does not cover every shipped module. A zygote exits after a minute
without forks, and from then on each kernel it forked keeps the modules it
imported as private memory.

Importing a module can also have side effects. For example, `cua` registers
itself as `cua` in `sys.modules`, which would shadow a workspace module of that
name in sessions that never enabled it.
[python_modules_test.gleam](../apps/albedo/test/albedo/kernel/process/python_modules_test.gleam)
checks that every declared and preloaded name is a shipped module.

For opt-in per-execution aggregates, stage definitions, compatibility and
coverage limits, see
[Python execution metrics](metrics.md#python-execution-and-agent-creation).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Python kernel state](kernel-state.md)
- [Direnv extension](../extensions/direnv/README.md)
- [Files extension](../extensions/files/README.md)
- [Image generation](../extensions/imagegen/README.md)
- [Harness runtime](runtime.md)
- [Storage migrations](migrations.md)
- [Plugins](plugins.md)
