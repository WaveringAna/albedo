# Python kernel state

A kernel snapshot carries serializable namespace values and selected kernel
state into a replacement. It is separate from the conversation projection
described in [compaction](compaction.md).
[`kernel.snapshot` and `kernel.restore`](../apps/albedo/src/albedo/kernel.gleam)
take a path and timeout and return a `Saved` report. A busy kernel returns
`Busy`. A missing state file returns an `Invalid` error.

## Saved namespace

[`save_state`](../python/runtime/cells/albedo_state.py) excludes the values of
names beginning with `_` and injected names. It records module import names,
serializes other values with `dill` when available or `pickle` otherwise, and
stores captured definition source separately. Each value is serialized on its
own, so a reference from one value to a class or function bound to another
top-level name is saved as that name. Restore loads values in the order those
references need and binds each to the restored object. An instance therefore
stays an instance of its class's name, and a replayed class definition does not
replace the loaded class.

The [kernel project](../python/pyproject.toml) includes `dill` so its locked
environment can restore values saved by older kernels that had `dill` installed.
On Python 3.15 and newer, the project pins an upstream `dill` revision because
0.4.1 cannot save closures on 3.15. Before returning to a released version,
verify that a fresh kernel on the same Python minor can restore and call a
closure that captures a local value. New snapshots include the writer's CPython
cache tag (for example, `cpython-311`) in `writer_python`, while older snapshots
omit this field. The snapshot also records the working directory and added
`sys.path` entries, writes a temporary file, and replaces the destination.

Definition source is saved regardless of name, so a private helper that a saved
function calls comes back with it. Several dotted imports can share one
top-level name. The kernel indexes their replay entries by that name so
rebinding it removes all of them in time proportional to its own entries, and
restore rebuilds this index from the saved definition keys.

The serialized values have a 64 MiB total limit and an 8 MiB per-value limit.
Definition source has a 256 KiB total limit and a 32 KiB per-definition limit.
The report lists saved names, skipped names and reasons, the engine,
definitions, and up to five large values. These limits apply to the listed
components, not a promise about the total file size.

When the value budget fills, the kernel can still save a function or class by
source. It reports the name as skipped only if the source also exceeds a limit.
If replay fails, the restore report names the failed definition.

## Restore and trust

[`load_state`](../python/runtime/cells/albedo_state.py) restores path entries,
kernel state, and definition source eagerly. For a matching writer, namespace
values stay in the snapshot until their names are used, and saved modules import
on first use. The outer pickle is scanned into file offsets without retaining
value bytes. The open snapshot descriptor keeps those offsets valid after a
checkpoint replaces the path.

The `restored` report lists available names, and `lazy` lists names not loaded
yet. If the indexed reader fails, restore retries the ordinary pickle reader and
keeps its value bytes pending in memory while logging the fallback to the kernel
log. If the saved working directory still exists, restore changes to it.

Before a cell runs, the kernel scans its compiled code and nested code objects
for names read or deleted. It loads those pending names first. A cell that
mentions `globals`, `locals`, `vars`, or `dir` loads every pending name. A
namespace lookup also loads a missing pending name, including reads by older
functions, `eval` or `exec`, threads, and `__main__`. Loading is serialized by a
reentrant lock, so concurrent readers get one object. Namespace membership,
length, iteration, and key views include pending names without loading them.
Values and items load their values.

When the snapshot fills,
[`cells.cold(limit=10)`](../python/runtime/cells/albedo_cell_tools.py) lists the
largest untouched variables by saved byte count. It excludes modules and
captured definitions. `cells.discard_cold("frames", "old_result")` removes only
the named values that are still pending and returns their byte counts. Neither
call loads the values. The next checkpoint can reuse that space. For a value
already in memory, use `del` or [discard unused names](#live-variables).

A binding written by a cell replaces its pending entry. CPython global stores
and deletes bypass dict-subclass methods, so code scanning also loads pending
targets of `STORE_GLOBAL` and `DELETE_GLOBAL`. This scan runs for cells and
their nested code, replayed definitions, and functions or classes loaded from
disk. After each cell and before a checkpoint, any live binding wins over
pending bytes. There is no profile or trace hook. A dynamically compiled string
that declares a global and deletes it before any read is not covered by that
scan.

Named references load their dependencies first. Definition replay keeps saved
classes pending rather than replacing them with fresh classes. Their replayed
source supplies a fallback if the serialized class cannot load. Functions with
captured source use the replayed function and its live globals. Replay defers an
import if every module it needs is pending. It runs `import http.server` even
when `http` is pending, because importing `http` alone would leave `http.server`
missing. Decorators and default arguments can load names they use during replay.

A first-use failure raises `RestoreError` with the name and reason. That pending
entry is removed, so later reads do not retry it, and the next snapshot lists
the failure in `skipped`. If a cell uses `globals`, `locals`, `vars` or `dir`,
the kernel skips unrelated names it cannot restore. A direct read in the same
cell still raises `RestoreError`. Restore still reports definition failures and
prior skips.

An untouched value is copied into the next snapshot in bounded chunks, without
unpickling or re-pickling it. Serializer reads of a pending function global use
the same named-reference encoding as other shared values, rather than loading
the global while saving. If the streaming writer fails, save reads pending
slices into bytes and retries the ordinary pickle writer, still without
unpickling pending namespace values, and logs the fallback. These fallback paths
preserve state if CPython's private pickle internals change, at the cost of
higher memory use than the indexed and streaming paths.

After a checkpoint replaces the path, still-pending slices retain the old
snapshot's inode through their descriptor. That disk allocation remains until
the last pending slice is loaded or discarded, or the kernel exits. The slices
are not reindexed against each new snapshot.

That descriptor is the kernel's own, not work it holds. The kernel names it in
the resources its [release check](../python/runtime/cells/albedo_quiescence.py)
ignores, so a restored kernel with unread values can still be released.

When the saved writer matches the running interpreter, restore can load
functions serialized by that interpreter. Across CPython minors, the same
bytecode can decode as different instructions. A function can appear to restore
successfully and then crash the kernel on its first call.

For a different or unknown writer, restore eagerly reads portable data and
recompiles captured definitions from source with the running interpreter. A
lambda with only a serialized code object cannot be recovered this way. Restore
reports its name so the session can recreate it from the original cell. If the
outer snapshot itself requires an unsupported constructor, restore reports an
error. This path creates no lazy entries. Its next checkpoint writes the current
writer tag, so later restores can be lazy without mixing interpreter-specific
blobs.

Before reading a different or unknown writer's state, the kernel copies the
original bytes into the session's `<session>.state.originals/` directory. The
SHA-256 of the contents names the copy. Later checkpoints can replace the active
snapshot while the original remains available. Local session transfers carry
these copies alongside the active state. A
[live kernel upgrade](../apps/albedo/src/albedo/kernel.gleam) saves into the old
run directory. On SSH, the daemon fetches the original from that host and
verifies its SHA-256 before it retires the old kernel.

Loading uses pickle and executes saved definition source. A state file therefore
belongs to the session's trust domain and must not be treated as safe untrusted
input. A successful restore does not imply every name survived. The `Saved`
report also includes `output_lost` when the saved kernel state reports lost
output or job-book channels. See
[`restore_kernel`](../python/runtime/cells/albedo_cells.py).

The [run extension](../python/bindings/execution/albedo_plugins/run.py) checks
each saved job record before restoring its handle. If a record has invalid
fields, the kernel includes the run extension's error in `output_lost`. The job
book preserves the cell that started each retained job. A job restored from an
older snapshot without that field appears without a parent.

## Live variables

[`cells.usage(limit=20)`](../python/runtime/cells/albedo_cell_tools.py) reports
footprint, cap, variable count, estimated bytes, common types and the largest
live variables. Each row names the last cell that mentioned the variable. Sizes
can miss nested data or count shared objects twice. Private names, modules,
functions, classes, `Paged` handles and injected bindings do not count.

The [namespace](../python/runtime/cells/albedo_state.py) saves cell numbers
across restores. It reads names from compiled code, including nested code and
helpers, without tracing execution. A branch that never ran can make a name look
recent. Dynamic lookups can hide a use.

`cells.discard_unused(through=30, keep=('samples',))` drops live variables last
used in cell 30 or earlier, except `samples` and globals named by helpers. It
returns estimated bytes by name. Check what you still need first. An old value
can still be an input to your next calculation. Finish other cells before
discarding names. If a helper looks up names dynamically with `globals()` or
`eval`, the warning explains why cleanup stops and the command raises an error.

## Unchanged snapshots

[`snapshot`](../python/runtime/cells/albedo_cells.py) reuses its previous report
without writing when the path and kernel change counter match and the file's
modification time and size still match. This is an optimization, not a content
integrity check. The kernel refuses a snapshot while cells are active or queued.
The save before a [memory-cap restart](kernel.md#memory-cap) is the exception.
It runs after the interrupted cell ends, even while a backgrounded cell still
runs, because the daemon ends that kernel next. A successful matching-writer
restore also seeds this unchanged check, so a snapshot before any work reuses
the original file. A portable restore does not seed it, because its next
snapshot must write the current interpreter's encoding.

Idle resting sessions also checkpoint their kernel namespace in the background
`checkpoint_idle_ms` (2 s) after a turn settles (`CheckpointKernel` in
[`session.gleam`](../apps/albedo/src/albedo/session.gleam)), reusing the
unchanged snapshot check above. While a checkpoint is in flight
(`checkpointing`), new turns, `AcquireKernel`, and releases park behind it so
the driver never rejects a cell with `Busy`. The background checkpoint writes
the state file on every settled rest whose namespace changed. If a later turn
crashes mid-cell before settling, a restarted kernel restores from that previous
rest's checkpoint rather than the unsettled cells.

Because nearly every kernel saves, its first checkpoint is part of its
steady-state memory.
[`albedo_state.py`](../python/runtime/cells/albedo_state.py) imports `pickle` at
module load. Before freezing its heap,
[`albedo_zygote.main`](../python/albedo_zygote.py) also calls `engine` to load
the selected serializer, including optional `dill`. Forks can then share those
imported objects. Keep serializer imports before the freeze rather than making
each fork pay for them at its first save. `engine` still selects the serializer
on each save and load, preserving the pickle fallback when dill is unavailable.

## State expiry

[`state_expiry.expired`](../apps/albedo/src/albedo/records/storage/sessions/state_expiry.gleam)
selects sessions whose last assistant activity has passed retention, with no
observed live kernel or running session. A missing activity timestamp does not
qualify. [`server.main`](../apps/albedo/src/albedo/lifecycle/server.gleam) sets
the default to 14 days. Set `ALBEDO_STATE_EXPIRY_SECONDS` to change it.

[`maintenance.expire`](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
protects captured owners whose status observation failed. An uncertain
observation must not authorize deletion. Loaded sessions delete their own
expired state through
[`session.expire_state`](../apps/albedo/src/albedo/session.gleam). Keep that
decision inside the session actor, where kernel boots start. The actor rechecks
for a kernel or work that uses one because the sweep's earlier report can become
stale.

The
[state file reclaimer](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
handles expired unloaded sessions and a separate orphan policy. Orphans are
state files for IDs absent from the known-session list, with a file modification
time at least one day old. This policy is distinct from session activity
retention. Successful state-file deletion also removes its jobs sidecar and
originals directory. A live swap can create an originals directory before the
first ordinary checkpoint. The sweep applies the same expiry rules to that
directory using its own modification time when the state file is absent.

## Saved pastes and uploads

Long pastes and uploaded chat files live under `$ALBEDO_HOME/pastes/<session>/`.
[`maintenance.prune_pastes`](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
runs during the same expiry sweep and uses the same
`ALBEDO_STATE_EXPIRY_SECONDS` retention.
[`pastes.prune`](../apps/albedo/src/albedo/records/attachments/pastes.gleam)
deletes each regular file whose modification time is older than the retention,
then removes empty session folders.

This policy uses file age, not session activity. An active conversation does not
keep an old upload. A transcript can still name a file that has been deleted, so
retained history does not mean the bytes are available. Deleting a session does
not itself delete these files. They remain until the age-based sweep removes
them.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [The detached kernel](kernel.md)
- [Compaction](compaction.md)
- [Session attachment](sessions.md)
- [Web client](web.md)
