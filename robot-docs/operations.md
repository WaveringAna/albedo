# Durable operation admission

Session creation, input admission, and compaction use identified operations and
durable receipts. Acceptance records a decision. It does not mean that a turn
completed or that external tool effects happened exactly once. The request and
response contract is in [`openapi.yaml`](../docs/openapi.yaml) and
[session lifecycle and recovery](../docs/http-sessions.md).

## Ownership and atomicity

[`operations.gleam`](../apps/albedo/src/albedo/records/storage/operations.gleam)
owns receipt lookup, duplicate checks, pending input, and operation outcomes.
`check_in` returns an existing matching receipt before checking a new ID. A
different fingerprint, kind, or target returns `id_conflict`.

The [HTTP adapter](../apps/albedo/src/albedo/http/http_api.gleam) reads the
transport fields needed to fingerprint an input. For messages, skills and ACP
blocks it checks the envelope and bounds large fields without running the full
admission schema. For example, a blank message has a durable refusal.
[Input admission](../apps/albedo/src/albedo/http/sessions/http_session_inputs.gleam)
looks up the original decision before checking message content or reading an
upload. A retry returns that decision even if the upload has expired.

`admit_pending_then` submits a transaction to the store writer.
`admit_pending_in` records the receipt and stores the input in the session's
[inbox](inbox.md) in that transaction. The inbox row carries the whole
submission and shares the receipt's ID. A pending input is a waiting inbox row
with a pending receipt.

[`conversation.gleam`](../apps/albedo/src/albedo/records/history/conversation.gleam)
commits identified session creation and its receipt together.
`create_child_identified` also commits family membership and the initial task in
the same transaction. The task is a single inbox row, which is a letter from the
parent carrying the child's first input under its receipt's ID. The transaction
fails if any part fails.
[Session creation](../apps/albedo/src/albedo/http/sessions/http_sessions.gleam)
accepts an older child request outside today's name, task or input ID limits
only to recover an existing decision.
[Stored receipts](../apps/albedo/src/albedo/http/sessions/http_session_resource.gleam)
keep the original submitted and resolved values.

## Recovery

Clients retain the operation ID and request while resolving an uncertain result.
The HTTP contract describes lookup, duplicate behavior, retention, and
cancellation in
[the input recovery contract](../docs/http-sessions.md#input-admission-and-outcomes).
[`operations.gleam`](../apps/albedo/src/albedo/records/storage/operations.gleam)
stores delivery state and provides pending input recovery and cancellation. A
client stopping its wait does not itself undo an accepted operation. Session
state and transcript ownership are described in [sessions](sessions.md).

## Human shell identity

Human shell commands have their own durable identity.
[`shell_commands.gleam`](../apps/albedo/src/albedo/records/commands/shell_commands.gleam)
admits commands, records output and completion, and tracks transcript attachment
and delivery. A finished command's receipt waits in the [inbox](inbox.md) under
the command's ID. Its `interrupt_orphans_in` marks orphaned running commands
interrupted during recovery. Attachment to history alone does not establish
provider delivery. `mark_delivered_in` records that state separately.

The shell-command response includes `model_text_bytes`, the UTF-8 byte count of
its model-facing receipt before timestamping. The shell owner computes it from
the same text it delivers. Clients use that count instead of rebuilding the
receipt or guessing the session ID's size. See also [sessions](sessions.md).

## Compaction receipts

The session actor admits compaction through
[`compaction_action.gleam`](../apps/albedo/src/albedo/session/turns/compaction_action.gleam)
and the existing operations store. Admission records immutable intent before
starting its worker, and completion records the result before replying.
Preparation failures preserve a successfully applied strategy. Session
initialization and daemon startup interrupt orphaned receipts without resuming
compaction as input. Deleting a session also settles its unfinished compaction
receipts.

The
[HTTP recovery contract](../docs/http-api-design.md#reload-kernel-upgrade-and-compaction)
owns retention, admission limits, and uncertain-result handling. Reload and
kernel actions remain synchronous until the compaction receipt pattern has
proved useful.

## Mesh ownership journal

Each of three paired homes must enroll the same voters with `quorum-enable` on
its [local control socket](../python/runtime/services/mesh/controller.py). The
[supervisor](../python/runtime/services/mesh/quorum.py) pins the ordered machine
IDs under `mesh/raft` and starts a separate Erlang VM. Only
[private Unix sockets](../apps/albedo/src/albedo/platform/mesh/albedo_mesh_dist.erl)
connect its hidden distribution driver to authenticated voter streams. Keep the
voter identity and Raft data together. Restoring an old copy or deleting the log
can invalidate prior decisions.

[`quorum-query`](../apps/albedo/src/albedo/platform/mesh/albedo_mesh_ra.erl)
reads the leader, term (`epoch`), session revision, pending effect and latest
checkpoint through a majority. An optional `key` selects a committed entry. The
group elects one leader for all sessions. `quorum-acquire` checks local
leadership and refuses a session with a pending effect. This check grants no
lease. `quorum-handoff` requests a leadership transfer to a voter and requires
no pending effect in any session. Check the leader again after an uncertain
result.

The leader accepts
[`quorum-append`](../apps/albedo/src/albedo/platform/mesh/journal.gleam) with
the current epoch, a session, a key and up to 16 KiB of JSON payload. The
journal retains each decision by session and key. Identical retries return the
original revision. A change of kind, payload or receipt target conflicts. After
`pending`, only a `receipt` naming that key in `effect` can advance the session.
On timeout, query the key and reconcile any external effect before recording its
outcome. Neither election nor replay runs a tool. These records are separate
from the local admission store. A `checkpoint` records caller metadata, not a
restorable session, and an election does not move a live turn.

Run the [loopback exercise](../test/manual/mesh/raft.py) in `nix develop` with
`ALBEDO_IROH_BIN` set to the built helper.

### Protected session execution

The [authority register](../apps/albedo/src/albedo/platform/mesh/journal.gleam)
is a separate state machine operation in the same Raft group. A consistent read
returns one latest value and revision per session. Only the controller issues
compare-and-swap writes. The group leader need not own the session. Upgrading
only some voters is unsafe: all must understand the authority operation.

The [controller](../python/runtime/services/mesh/recovery/ownership.py) writes a
durable marker under `mesh/protected` before enrollment. The
[session fence](../apps/albedo/src/albedo/platform/mesh/fence.gleam) applies
even with mesh networking disabled. Before admission the controller changes
`idle` to `busy` under quorum, binding work to its own incarnation and the
session actor's generation. Lost replies never authorize execution. A busy
reservation does not expire. The actor rechecks it before queued work can run.
The marker also blocks conflicting moves and non-chat mutations. It does not
fence independent terminal processes, private extension state or external
systems.

To seal, the controller refuses new entry without queuing behind the actor,
checks the
[actor barrier](../apps/albedo/src/albedo/session/session_failover.gleam), and
requests [a native export](../apps/albedo/src/albedo/session/checkpoints.gleam).
The export drains outstanding writes and checks eligibility on its snapshot.
[Cold storage](../python/runtime/services/mesh/recovery/snapshot.py) validates
session, targets, activation, manifest and segment digests. It preserves the
last committed checkpoint while gathering a new one. The controller records
`idle` with that digest only after all initial holders or a subsequent majority
acknowledge durable copies. A cancelled enrollment discards unpublished data.

A standby must observe owner loss, confirm it with the other survivor, verify
the committed digest and find an unused local ID before it can replace the exact
`idle` revision with `promoting`. A concurrent admission or another promotion
can win instead. Only the winner restores, using the existing import receipt.
The owner remains fenced until activation and workspace verification succeed. A
stale session is never overwritten. Terminal failures can be reviewed only on
the busy owner with explicit confirmation of the current revision; the
`reviewing` state prevents further work even if the subsequent export fails.

The [three-daemon test](../test/manual/mesh/failover.py) covers clean owner
loss, interruption after a tool effect and explicit review. See
[operator commands](../docs/mesh.md#protect-a-session-with-three-voters).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [Inbox](inbox.md)
- [Client commands](commands.md#client-commands)
- [Provider requests](provider-requests.md)
