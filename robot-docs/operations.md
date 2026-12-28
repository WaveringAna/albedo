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

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Session attachment](sessions.md)
- [Inbox](inbox.md)
- [Client commands](commands.md#client-commands)
- [Provider requests](provider-requests.md)
