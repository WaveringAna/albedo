# Change Albedo

These project rules guide implementation changes. The linked feature pages
describe current behavior and its limits.

## Use Marmot for database access

Define each query in a Marmot SQL source beside its owning feature. Use its
generated operation directly. Reject inline SQL, handwritten binders and row
decoders, and wrappers that only forward a query or translate its result. Put
reusable execution behavior in the shared store or generator. Do not build
per-feature query orchestration. Keep each extension's SQL, generated bindings,
schema, and migrations in its own package.

Preserve the transaction or snapshot required by the operation. When generation
cannot express a required operation, address the gap in the shared tooling and
verify the database behavior. Track existing raw paths as unfinished migration
work. See [Generate typed queries](migrations.md#generate-typed-queries).

Use `storage.snapshot` when several reads must see one state. Read a set of
sessions with one batched query, such as `sessions.agent_snapshots`,
`sessions.in_origins`, `sessions.counts_by_cwd`, `mail.open_counts`, or
`worktree.for_sessions`, instead of one query per session or a scan of every
session. See [extension storage](extensions.md#extension-storage).

Give a table keyed by session `REFERENCES sessions(id) ON DELETE CASCADE`, so
deleting the session removes its rows in the same transaction. Register a
`CleanPlugin` only for rows that a cascade cannot reach, such as a table with no
foreign key to `sessions`, and do not register both for one table.

## Choose the owning layer

Find the subsystem in the [wiki index](README.md) and the
[daemon source](../apps/albedo/src/albedo). Mirror its layout under
[daemon tests](../apps/albedo/test/albedo). Keep integration tests that compose
extracted extensions in the application's
[composition tests](../apps/albedo/test/albedo/assembly/composition). Keep each
extension's implementation notes in its `README.md` and user instructions in its
`guide.md` when it has one.

Add capabilities through typed [plugins](plugins.md). Keep HTTP admission and
wire encoding in daemon adapters, composition and kernel lifecycle in the
[runtime](runtime.md), and feature state with its owning extension. The
interfaces are defined in
[`extension.gleam`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam).

Use the command's `Context.state` operations, typed SDK session operations, or
supplied session callbacks to reach session behavior. Do not mutate a session's
state from an extension. Resolve cross-extension dependencies from the
applicable active selection, using
[`host.Context`](../packages/albedo_sdk/src/albedo_sdk/host.gleam) or
`extension.Daemon` rather than a captured installation registry. See
[commands](commands.md) and [extensions](extensions.md).

Add an actor when ordering, concurrency, or resource lifetime requires one. A
plugin declaration alone does not require a process.

## Write Gleam and keep values typed

Write new code in Gleam, including process state, monitoring, actors,
validation, and binary operations. Use `gleam_erlang`, `gleam_otp`, and the SDK
helpers. Keep Erlang only for what Gleam cannot express, such as catching
exceptions, opening ports, or calling OTP functions without a Gleam library.
Keep that Erlang code as a thin binding with a comment explaining why it stays
in Erlang, and keep policy and orchestration in Gleam. When a change touches an
Erlang module, move whatever Gleam can express in the same change.

Represent a closed set of OTP tags with a Gleam custom type at the binding. For
example, declare a port information item with the variant `OsPid` and accept
that type in the `port_info` binding. On the Erlang target, `OsPid` encodes as
`os_pid` and `Active(False)` encodes as `{active, false}`. Pass the constructor
directly. Do not convert it to a string or rebuild it with `atom.create`. Keep
`Atom` when the interface accepts arbitrary atoms. Check the exact spelling,
arity, and field order before typing a foreign term. Decode open-ended replies
before treating them as a closed type.

Keep typed values through internal operations and encode JSON at the wire
boundary. Do not encode an observation to JSON and parse it again to add fields.
A [`command.StateOp`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)
returns a typed `StateResult`, so add a variant when a caller needs an
operation's data rather than decoding `JsonState`. See
[contributing commands](commands.md#contributing-commands).

Tests follow the same rule. Write a test, or a test support module, in Gleam,
with `@external` bindings for the OTP calls it needs. Do not `-include` a
generated Gleam record header in Erlang, and do not build or match a Gleam value
as a positional tuple there.

Because `gleam build` does not recompile an Erlang file when only the header it
includes changes, a test in Erlang runs a stale module after a record change and
fails with `badrecord`. By contrast, a Gleam module that reads another process's
mailbox coerces each message to its Gleam type and matches the constructor, so
the compiler keeps it in step with the type.

Carry a refusal as a typed value from the place that decides it. Daemon
operations return a
[`Refusal`](../apps/albedo/src/albedo/platform/refusal.gleam) variant, and
`refusal.failure` is the only place that chooses its HTTP status, problem code,
and sentence. A storage or dependency failure that no caller treats specially
travels as `Unavailable`. Add a variant when a caller needs to tell the failure
apart.

Keep unfinished-output projection policy in
[`active_output.gleam`](../apps/albedo/src/albedo/observation/active_output.gleam).
Its spill
[store](../apps/albedo/src/albedo/records/storage/active_output_store.gleam)
owns file operations. Do not reconstruct output by replaying events when a typed
projection is available.

## Keep reusable code in workspace packages

Put reusable libraries in [workspace packages](workspace-packages.md). Keep
Albedo policy in their callers. Use `gleam add` or `gleam add --dev` for
dependencies. Follow the [manifest workflow](workspace-packages.md#checks) and
[package layout](workspace-packages.md#add-a-package). Use the shared
[Nix builder](workspace-packages.md#nix). Never seed the package under test or
include dependency tests in production library inputs.

Pin external flake inputs to canonical repository URLs or versioned release
tags. Verify changed URLs directly with `git ls-remote` or `curl`. A warm store
can hide an endpoint that fails on a clean runner.

Rebuild before attaching a CLI to test package changes. After moving a module
out of the daemon without renaming it, run `gleam clean` in `apps/albedo` before
a bare `gleam run` or `gleam test`. The
[launcher](workspace-packages.md#how-albedo-consumes-a-package) handles stale
beams when it builds the daemon.

## Reuse runtime helpers

For extension imports and native bindings, follow the
[SDK import contract](extensions.md#sdk-imports-and-native-bindings). Keep
shared extension helpers in the SDK,
[`packages/albedo_sdk`](../packages/albedo_sdk), and call their Gleam APIs.

With [`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam), use
system time for durable timestamps and monotonic time for elapsed durations.
Request an explicit native time unit. Keep a scaled test timer and the deadline
it checks consistent.

Use
[`albedo_bytes/scalars`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam)
for scalar-bounded previews and names, and use `scalars.take_bytes` for
byte-bounded UTF-8 prefixes that stop on a scalar boundary and release the
source binary. Do not allocate a codepoint list for the entire input just to
truncate a prefix. Scalar limits and grapheme limits serve different purposes.

Use [`albedo_bytes.utf8_lossy`](../packages/albedo_bytes/src/albedo_bytes.gleam)
for lossy UTF-8 decoding at untrusted binary boundaries. It replaces each
maximal ill-formed subpart and any trailing partial byte with `U+FFFD`, and
returns valid byte-aligned UTF-8 without copying. Its cost grows with every
invalid byte, so decode output that a program or peer controls with
`albedo_bytes.utf8_lossy_prefix`, which decodes at most a byte limit. Bound the
bytes a collector keeps as well, as `local_command.collect` and the helper
runner do.

Use [`albedo_file.read_within`](../packages/albedo_file/src/albedo_file.gleam)
for canonical root-contained bounded file reads. It resolves every path
component and symbolic link inside the canonical root, requires a regular file,
and returns `TooLarge` when the file exceeds the byte limit. The reader opens
each component relative to a directory descriptor with no-follow and nonblocking
flags. It checks the opened file's type and identity before reading. A FIFO is
refused as `NotRegular` without waiting for a writer.

Keep a path's identity out of lossily decoded text. A lossy decode turns each
invalid UTF-8 sequence into U+FFFD, so a decoded name can spell another file's
name. [`vcs`](../apps/albedo/src/albedo/workspace/vcs.gleam) leaves a record
that holds U+FFFD out of tracked, ignored, and changed paths for that reason. It
still counts such a record in a repository's `changed` count, so a checkout
whose only change has such a name does not look clean.

Use [`shared`](../apps/albedo/src/albedo/runtime/shared.gleam) for long-lived
immutable values shared across processes. Release a handle at the end of its
owner's lifetime. Do not turn changing provider caches into repeatedly replaced
compound persistent terms. Use
[`albedo_process/memo`](../packages/albedo_process/src/albedo_process/memo.gleam)
for changing per-key caches with expiry. Capture compact arguments in stored
callbacks rather than the whole actor state.
[`session_namespace.watch_kernel`](../apps/albedo/src/albedo/session/history/session_namespace.gleam)
demonstrates that pattern.

A process that waits after handling large binaries keeps them referenced until
its next collection, and a waiting process does not collect. Call
[`albedo_process.collect_over`](../packages/albedo_process/src/albedo_process.gleam)
where such a process goes idle. The
[SQLite reader pool](../packages/albedo_sqlite/src/albedo_sqlite/readers.gleam)
does so after each read, and
[`sdk/worker.receive`](../packages/albedo_sdk/src/albedo_sdk/worker.gleam)
before each wait.

Do not rebuild a value from a turn's whole history on every request:
[`result_view.request_entries`](../apps/albedo/src/albedo/kernel/execution/result_view.gleam)
hands back the tool output views it rendered, and the model loop passes them to
the next request.
[`result_view_test.gleam`](../apps/albedo/test/albedo/kernel/cells/result_view_test.gleam)
checks that reusing rendered views skips re-parsing earlier cell outputs.

Use
[`albedo_process/actor_call.try_call`](../packages/albedo_process/src/albedo_process/actor_call.gleam)
for finite monitored waits. A timeout does not cancel accepted work. Keep inner
waits within their callers' deadlines so the inner operation can return its
failure. Use `actor_call.await_reply` or a lifetime protocol when the caller
must hold an ordering boundary until a definite outcome or owner death.

Use
[`albedo_process/within.run`](../packages/albedo_process/src/albedo_process/within.gleam)
for work that is not an actor call and whose duration a slow disk, a hung mount,
or a held lock can stretch. It runs the work in a helper process and kills that
helper at the deadline. Killing the helper frees any lock it held, while the
blocked system call still returns on its own.

Serve buffered JSON routes through `service.routes` and `http_api.Routes`. The
SDK uses the generated router and operation catalog for path and method
selection, query names and body parsing. Send validators in `ETag` and
`If-Match` headers, refuse `limit` below 1, and call `invalidate` after every
committed write, whether it came from a route, an RPC, or a command. Update
`docs/openapi.yaml`, the CLI, and the web client in the same change as a route's
shape. See [HTTP services](plugins.md#http-services).

A daemon route that clients use to find a live daemon must not wait unboundedly
on such work. `GET /server` omits the dismissed-notice filter when it takes
longer than 1.5 seconds, while still failing immediately on a real error. Keep
slow reads such as quota readings on their own routes (`GET /usage/quota`), not
on the handshake. The workspace routes refuse a local folder read after 30
seconds.

## Preserve extension lifecycle boundaries

Core and SDK modules reach extension behavior through plugin contracts in the
active composition. The kernel runtime under
[`albedo/kernel`](../apps/albedo/src/albedo/kernel) is core-owned, and the
skills catalog under
[`albedo_sdk/skills/`](../packages/albedo_sdk/src/albedo_sdk/skills) is
SDK-owned. Extensions import only the parts the
[SDK import contract](extensions.md#sdk-imports-and-native-bindings) allows.

Keep discovery read-only. A catalog read must not boot Python, allocate managed
resources, execute commands, or contact providers.
[`runtime/catalog.gleam`](../apps/albedo/src/albedo/runtime/catalog.gleam) owns
discovery, and
[`runtime/preparation.gleam`](../apps/albedo/src/albedo/runtime/boot/preparation.gleam)
owns preparation work.

Distinguish installed extensions, saved selection, and loaded composition. Use
installation for schema and deletion ownership, and use the loaded composition
for session capabilities. Do not leave callable contributions from a failed
bundle. See [extensions](extensions.md).

Give each allocated resource a cleanup owner. Use the owned preparation contract
when a resource must survive handoff. A resource must establish its lifecycle
monitors before reporting readiness, and adoption must finish before
publication. Make close callbacks idempotent.
[`sdk/worker.gleam`](../packages/albedo_sdk/src/albedo_sdk/worker.gleam) and
[`composition.adopt`](../apps/albedo/src/albedo/assembly/composition/composition.gleam)
implement these contracts. Legacy managed callbacks do not acquire them
automatically.

Keep kernel replacement in the runtime. When a caller owns a live session, use
`runtime.apply_change` or `apply_desired` and reconcile the surviving session
from either result. Do not add a separate snapshot-and-replace sequence in an
HTTP handler. When applying a change fails, preserve the saved intent. A
database rollback cannot restore a process that has already stopped.

Before changing reload behavior, identify the selection each handler uses, the
owner that closes each resource, and the state retained after failure.

## Keep actor handlers responsive

Keep lifecycle waits and slow work outside session actors. Command handlers must
run outside the actor whose state operations they call. A handler that waits on
its own actor deadlocks. See [commands](commands.md) and
[`session.gleam`](../apps/albedo/src/albedo/session.gleam).

Keep read-modify-write work on the writer through
[`store.query`](../packages/albedo_sdk/src/albedo_sdk/store.gleam). Use
`query_then` when an actor must remain responsive while a write commits. Publish
the result after commit, not after enqueueing. Call `store.after_commit` inside
a `query`, `query_then`, or `writing` run to register a callback on the writer.
A rolled-back transaction drops registered callbacks. A run that returns an
error without rolling back keeps them, because what it wrote has committed. Each
callback must only send or update fixed atomic observations. For observations,
prepare bounded counts before registration. Never scan rows, call the store or
another actor, or wait on a lock in the callback.

Never read settings or take the settings lock inside a writer callback. The only
lock order is settings lock, then writer: core configuration, default
publishing, and `credentials.replace` hold the settings lock while they wait for
the writer, so a writer callback that waits for that lock stalls every write
until the lock times out. Read what the callback needs first, such as an
extension's settings, and pass the value in. A value read before the writer can
be stale by the time the callback commits, so a check that must hold at commit
reads SQLite inside the callback instead: read global extension defaults with
[`selection.default_in`](../packages/albedo_sdk/src/albedo_sdk/selection.gleam),
`session_enabled_in`, or `deliverable_in`, which read the defaults published to
`extension_defaults`. Keep `creds.json` writes outside the writer as well. Use
[staged extension secrets](auth.md#staged-extension-secrets) when a secret must
stay consistent with a row.

Keep SDK mail insertion and stored-image writes on the connection supplied by
the feature transaction. Notify clients after that transaction commits.

Inside a snapshot, use the supplied connection for related reads. Do not write,
retain the connection, or call Store-level APIs from the callback. Do not wait
for capture-reader admission inside the session actor. The separate capture
connection exists to avoid that ordering problem.

Reserve runtime producer storage before sending payloads or creating completion
relays. Use the public runtime entrypoints instead of sending request messages
directly. Keep a request's reservation through deferred work and shared waiters,
and tag completion with the applicable generation. Withdrawing a requester must
remove only that requester's waiter without cancelling another requester's
shared work.

Count runtime workers from monitored tickets, not session ownership maps. Keep
cleanup capacity separate from public preparation and observation. Reserve
cleanup bookkeeping before resource allocation. A stale generation still
consumes computation capacity until its worker settles, and an unconfirmed
cleanup retains its resource callback and cleanup credit afterward. Preserve the
runtime's failed-stop fencing and result acknowledgment protocol. See the
[runtime admission contract](runtime.md#admission-and-worker-lifetime).

Register `stop_before_close` for resources that read the store on their own
schedule. The stop callback runs on the writer and must not call the store. Keep
resource shutdown within the store's lifecycle. See
[`store.gleam`](../packages/albedo_sdk/src/albedo_sdk/store.gleam).

`store.close` stops registered `stop_before_close` users and returns `Ok(Nil)`
once every connection of the store is closed, so the next open or the
[startup check](migrations.md#refusal) finds the database files in their final
state. It waits five seconds, and `store.close_within` takes the caller's bound.
Both return `Error(CloseTimedOut)` when the writer has not confirmed in time.
The close is then still queued, and the files are not yet final. A caller that
depends on them, such as runtime shutdown before the daemon halts, reports the
timeout instead of carrying on. Closing a store that has already closed its
connections returns `Ok(Nil)`. A writer that stopped without closing them, by
crashing or being killed, returns `Error(CloseFailed)`, because nothing proves
the files are final. So does a close that SQLite refuses for any of the store's
connections. Only the writer's confirmation, or the marker it sets once every
connection closed, counts as closed.

The daemon drain hands its deadline down instead of each layer keeping its own.
`drain.within` passes the end of the drain to its steps, and the registry stops
the runtime with `runtime.stop_by`, a step margin before that end. A stop that
arrives while shutdown is running moves its deadline earlier, never later. The
runtime stops its spares, kernels, and compositions, then closes its store in
short slices, all within what is left of that deadline, and answers before it.
The inner wait therefore ends, and reports why, before the outer one gives up.
Teardown runs in a process of its own. The runtime does not close storage under
teardown that is still running past the deadline. That process closes the store
once teardown ends, even after the runtime has answered and exited. The wait for
in-flight boots and stops to settle before shutdown begins is not bounded by
that deadline. The runtime releases the installed extensions when it answers a
stop, or when its actor exits without answering, never while the actor may still
use them. A `runtime.stop_by` that gets no answer fails without releasing them.
Close a SQLite connection you open yourself with
[`albedo_sqlite.close`](workspace-packages.md) from the process that ran its
queries. If a process runs queries on a connection owned by another process,
such as a session actor running a capture on a lent reader, call
`albedo_sqlite.release` before handing the connection back, because the owner's
close collects garbage only in the owner process.

For schema changes, preserve the
[foreign-key indexing rule](migrations.md#foreign-key-indexes). Unindexed child
lookups can make deletion block the writer.

Keep the constructor names, field order, and arity of every type stored as an
external term, and load the modules that name its constructors before a safe
decode. See [persisted terms](migrations.md#persisted-terms).

Decide whether each migration is additive or breaking, and declare it. Prefer an
additive change. A breaking migration makes every older build refuse the home,
so users can roll back only by restoring a backup. Never rename a recorded
migration or drop its name. See [downgrades](migrations.md#downgrades).

## Preserve client conventions

Use lowercase for settings titles, navigation, controls, and status labels.
Preserve the spelling of service names, acronyms, and user-entered values. Give
the same destination the same name in the [web](web.md#settings) and
[terminal](tui.md#settings) clients. Name the service once on its row, such as
**Honcho**. Use a separate action, such as **sign in**, on the button or
keyboard hint.

For terminal screens, follow
[Add or change a terminal screen](tui-contributing.md). Reuse the shared layout,
filtering, confirmation, and request-generation contracts. Check the result
visually using the repository's
[UI review instructions](../AGENTS.md#inspect-ui-changes).

## Preserve provider and retry boundaries

Keep `ModelProviderPlugin`, `ModelContext`, and `Upstream` as the provider
boundary. Shared request and replay types belong in the
[`albedo_model`](../packages/albedo_model/src/albedo_model.gleam) package, and
the shared OpenAI-compatible wire module belongs in
[`albedo_openai`](../packages/albedo_openai/src/albedo_openai.gleam). Provider
identity, signing, file handling, and body repair remain provider-owned. Reuse
shared codecs and transport where they fit.

Keep replay reduction and protocol encoders in shared wire packages. Put gateway
routing and billing in the extension. Preserve the
[SDK's route binding](../packages/albedo_sdk/src/albedo_sdk/extension.gleam) for
`Upstream.count` and `Upstream.stream` so credential acquisition and provider
calls share the same transport.

Keep credential recovery separate from request encoding. Preserve the error
variants, cancellation behavior, usage, and account attribution used by
recovery. Do not add another broad retry loop around the existing model-loop and
transport retries. See [authentication](auth.md) and
[provider requests](provider-requests.md).

After an interrupted or uncertain operation, inspect its receipt or effects
before retrying. A missing answer does not establish that the operation did
nothing. Keep operation identity across retries where the
[admission contract](operations.md) requires it.

## Handle uploaded files

Treat client-side attachment checks as convenience. The daemon validates names,
encoding, counts, and sizes again and decides admission. Build storage paths
from daemon-owned identity, such as the session, input ID, and content hash. Do
not use the uploaded filename as a path component.

Record attachment metadata in the submission that owns the message. Do not infer
that a message had an attachment from text that looks like a label. Do not
resend changed attachments under an old input ID. A transcript can outlive the
saved bytes, so do not promise that a file named in history is still readable.
See [saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads) and the
[web client's attachment rules](web.md#chat-attachments).

## Test the observable change

Follow the [test policy](writing-tests.md) and
[change-specific checks](testing.md#choose-checks). Keep upgrade coverage while
the old formats remain supported. See [migrations](migrations.md) and
[performance checks](perf.md).

## Related pages

- [All topics](README.md)
- [Extensions](extensions.md)
- [Test execution](testing.md)
- [Test policy](writing-tests.md)
- [Workspace packages](workspace-packages.md)
