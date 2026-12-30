# Session lifecycle and recovery

This reference describes session identity, durable input, cancellation, and
recovery. [OpenAPI](openapi.yaml) owns exact variants and fields.
[HTTP API behavior](http-api-design.md) defines common authentication, errors,
and pagination.

## Session representations

`SessionSummary` and `Session` in [OpenAPI](openapi.yaml) define the
representations.
[`http_session_resource.gleam`](../apps/albedo/src/albedo/http/sessions/http_session_resource.gleam)
projects session reads. [Session ownership](../robot-docs/sessions.md) describes
the actor behind them.

Protocol 5 uses separate operations for the snapshot at `/sessions/{id}`,
configuration at `/sessions/{id}/configuration`, and live status at
`/sessions/{id}/status`. Live events arrive on a session follow of the
[event socket](http-streams.md#event-socket). The old `view` selectors are not
supported.

Each summary captures its live status, progress, activity, and cursor together.
A family address stays stable when a display name changes. Configuration has a
separate canonical resource and validator, so unrelated live progress does not
invalidate an edit.

Pinning assigns a shared order once. Repeating a pinned value does not move the
row or increment its visit count. Unpinning clears the order. Visit counts
change only through the identified visit operation.

Activity is a bounded display projection, not a second transcript. It includes
the current partial line, generated-output counters, and identity-bearing input
and answer observations. Clients derive rates from successive samples and apply
initial identities without replaying old animations. Argument previews stay in
progress rather than being copied into activity lines.

Kernel metadata is observational. A read does not prepare Python or expose
executable process handles. Unknown job counts and lists are null. A known empty
list is empty, and a bounded job list can be shorter than the reported count.

Pending input summaries omit images and expanded model input. A continuation can
consume a durable position without adding a text row. `input_order` is zero
before admission and records the greatest accepted order thereafter.

Optional compaction progress describes the current strategy stage, completed
units, and a nullable stage total. Compaction progress is transient state, not
transcript content, and a stage count is not an overall percentage. Clients can
display elapsed time from the shared start timestamp. Main-request preparation
and terminal outcomes clear this state.

Usage timing belongs to the provider call that produced the observation. Missing
timing remains null. Estimated token counts and provider-reported counts remain
separate. OpenAPI supplies the bounds and optional-field rules for these
projections.

## Collection reads

`GET /sessions` accepts `sort=activity|frequent`, and optional `parent_id`,
`family_id`, `started_by`, `workspace`, `search`, `archived`, `acp`, `worktree`,
`pinned`, `children`, `empty`, and `needs_reload` filters:

- `worktree=true` keeps only managed worktree sessions, while `worktree=false`
  excludes them, including sessions in
  [removed worktrees](../robot-docs/worktrees.md#filter-sessions-by-worktree).
- `parent_id`, `family_id`, and `started_by` are mutually exclusive. `family_id`
  selects the containing root and all descendants. `started_by` selects the
  sessions one session started: its direct children, and the root peers recorded
  as started by it.
- `children=true` keeps only sessions with a parent, while `children=false`
  keeps only roots; without it both are listed.
- `search` matches display names, ID prefixes, and the last segment of the
  working directory. At three Unicode scalars or more it also looks for the
  literal text in each transcript row, ignoring case. For example,
  `duplicated reads` finds that phrase but not `reads were duplicated`. A
  transcript-only match includes `search_match`, an excerpt from the newest
  matching row. Each session appears once, in the requested sort order.
- `sort` defaults to `activity`. `frequent` sorts by opens, activity, and ID,
  while pinned state remains available for client grouping.

The CLI's prompt, read, send, and stop workflows resolve a full lowercase UUIDv7
with `GET /sessions/{id}/configuration`, including child sessions. Only
shortened IDs search the root-session collection and require an unambiguous
match.

Parent and family filters are mutually exclusive; naming both returns `400`. A
missing requested family returns `404`, while an existing parent with no
children returns an empty page.

The response is a page of `SessionSummary` objects. Each summary carries the
configuration ETag from the same durable capture as its displayed settings, so
clients retain that validator when queuing a change. A family query also returns
`family: { "root_id": ..., "revision": ... }`. Clients build agent trees from
`parent_id`, `address`, and `depth`, with no second agent identity or graph
endpoint. Clients can traverse all pages.

A page asks all its loaded sessions for their live state at once and waits up to
1.5 seconds. A session that does not answer, for example because a rewind of a
long history holds it, does not fail the page. Its row keeps the saved facts and
reports phase `preparing` with no run, because the daemon cannot confirm that it
is idle. Its `cursor` is null, as for a session that is not loaded, so any later
activity event replaces the row's live state. A session that is not loaded
reports `idle`.

A `sessions` follow on the event socket is the
[collection watch](http-streams.md#collection-watch-and-overload).

## Creation, forks, and children

`PUT /sessions/{session_id}` requires a fresh client-generated UUIDv7 and
`If-None-Match: *`. Its body follows `SessionCreationRequest` in
[OpenAPI](openapi.yaml):

| Kind            | Behavior                                                                                      |
| --------------- | --------------------------------------------------------------------------------------------- |
| `new`           | Create an independent session with resolved defaults.                                         |
| `fork`          | Copy a durable prefix into an independent session.                                            |
| `child`         | Create a family member together with its initial durable task.                                |
| `side_question` | Continue a captured [side-question exchange](#side-questions) in an independent session.      |
| `acp`           | Create an editor-owned session with its initial [MCP overlay](#acp-sessions-and-attachments). |

[`session/creation.gleam`](../apps/albedo/src/albedo/session/session/creation.gleam)
owns canonical intent. OpenAPI defines the required fields of each variant. Do
not infer the union from the ordinary new, fork, and child flows alone.

The daemon resolves defaults once at first admission. Child creation, family
membership, creation decision, and initial input admission commit together, so a
rejected task leaves no orphan child. The child task is ordinary identified user
input. Forks preserve full durable tool arguments and results, image references,
captured execution traces, continuation boundaries, and selected extension
overrides. They copy no Python namespace, live jobs, progress, or usage totals.
The daemon closes incomplete tool exchanges at the chosen checkpoint using its
existing history rules.

`POST /sessions/{session_id}/rewind` is the in-place counterpart. It takes a
`checkpoint_id` of a user message and an optional `summary` request. The session
must be idle. The daemon copies the whole session into a new archived session
first, deletes every row from the checkpoint on, and recomputes derived state
(preview, tool-call index, captured traces, LCM nodes, and image references).
The session actor stops, so attached streams reconnect and reset.

`input` returns the removed message's text for the composer. With `summary`, the
daemon summarizes the removed tail before changing anything and adds the result
after the cut as a note from origin `rewind`. A failed summary leaves the
session unchanged. Rewind does not revert the Python namespace or files on disk,
and it requires capability `history_rewind: 1`.

Successful session creation returns `201` with `Session`, its `Location`, and
`ETag`. A retained rejected creation returns its original problem and admission
status on retry, while an existing session fails the create precondition with
`412`.

Recovery reads the session and compares `creation.submitted` structurally with
the original intent. The descriptor preserves the canonical submitted intent
with exact string contents, and clients compare it according to its schema,
including optional-field rules. Matching intent proves creation, while a
different intent is an ID conflict. Resolved workspace and provider defaults
appear in `creation.resolved` without changing the submitted descriptor. Current
model, title, or workspace cannot replace that provenance check.

Sessions stored before immutable provenance was recorded return
`creation: null`. They remain readable, editable, and forkable, but cannot prove
a matching creation request. Migration never invents submitted intent from their
current configuration. Every newly admitted creation has provenance. Conditional
creation follows
[HTTP If-None-Match semantics](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.2).

Creation decisions and deletion tombstones remain queryable at the same URI.
Rejected creation reads return their original problem with `decision` metadata.
Deleted session reads return `410 session_deleted` with creation provenance. An
unknown young ID returns `404` and cannot prove that an in-flight `PUT` will
never commit. Recovery retains the same intent and identity.

`GET /sessions/{session_id}` returns `Session`. `tail`, defaulting to 0 with a
maximum of 200, selects the recent history window, though the byte bound can
shorten the window. Status, progress, pending ownership, and the cursor share
one session-actor capture, and history is read through that capture's durable
high-water mark. The configuration view does not accept `tail` or stream cursor
parameters.

## Changes, visits, and deletion

### Configuration edits

`GET /sessions/{session_id}/configuration` returns only editable metadata,
preferences, overrides, and revision, with a strong `ETag`. Family membership is
not configuration. The `family_revision` appears only on the session
representation and its summary, so a child spawning, closing, or being deleted
never makes a client's observed configuration stale. The session read and its
summary carry the configuration validator as `configuration_etag`, so a client
can edit without reading the configuration first; the session read also carries
`context_window` and the `effective_selection` that overrides and defaults
resolve to.

`PATCH /sessions/{session_id}/configuration` accepts `name`, `provider_profile`,
`model`, `effort`, `preferences`, and `selection`. Model and composition changes
require an idle session. An empty or null `name` restores the automatic title
for a root, or the original family name for a child. A name the model chose with
`/rename` is that automatic title, kept apart from configuration so it never
changes the configuration validator, and the person's own `name` outranks it.

Pin and archive changes are shared preferences. `PATCH` requests set explicit
values and never toggle or increment preferences.

When model or profile changes without an explicit effort, the daemon preserves
the saved choice. `inherit` follows the profile override or model default, while
`default` bypasses the profile override. New sessions use `inherit` when effort
is omitted or null. In a session `PATCH`, an explicit null restores legacy unset
behavior. Explicit levels and inherited profile overrides unsupported by the
selected model fail validation without changing saved state.

`selection` has `extensions`, `skills`, `instructions`, and `mcp` maps keyed by
their catalog IDs. Selection maps accept `true`, `false`, or `null` to clear the
override and inherit the global default. Enabling one compaction strategy clears
competing earlier `true` overrides to inheritance, while enabling multiple
strategies in the same patch returns `400 selection_conflict`. Explicit `false`
or `null` choices keep their meaning.

`mcp` entries enable or disable installed server definitions using their stable
definition names, while definitions and secrets belong to shared settings. Skill
and instruction choices also include the write-only `catalog_revision` from the
discovery read, and a stale catalog returns `409 catalog_changed`.

The session owner prepares a valid candidate before committing the patch, and
editable session data and preferences commit together through the store owner.
The response returns `SessionConfigurationChange` with `resource` (the saved
configuration and its validator) and `application` (`desired_revision`,
`loaded_revision`, and `needs_reload`).

For example, a session selection patch clears one override and disables a skill:

```json
{
	"selection": {
		"extensions": {"browser": null},
		"skills": {"candidate-123": false}
	},
	"catalog_revision": "observed-discovery-revision"
}
```

This request does not change the default for new sessions. The terminal and web
clients follow a model change with a `PATCH /settings/providers` that saves the
model on its profile and sets `default_profile`. If that second request fails,
the session keeps its confirmed model change.

### Workspace moves

Workspace moves use `PATCH /sessions/{session_id}/configuration` with
`workspace`, the observed `family_revision`, and the observed configuration
`If-Match`. The daemon validates the destination and captures following
descendants under the family revision. A busy target session returns
`409 session_busy` before any move, and the UI retains its deferred move intent.
An idle parent can move while a descendant is busy.

Destination metadata and deferred descendant intents commit in one store
transaction before kernel cleanup. Busy descendants finish their captured turn
in the old workspace and apply the new workspace at idle. The move's
`deferred_ids` names them. This intent survives client disconnect and daemon
restart.

The move preserves transcript and family addresses, resets affected kernels and
Python namespaces, and returns `SessionConfigurationChange` with `resource`,
`application`, and `move`. The `move` object reports `applied_count`,
`deferred_count`, `applied_ids`, `deferred_ids`, `truncated`, and cleanup
`warnings`. If `move.truncated` is true, clients refresh the family rather than
repeating a move to discover its result.

A cleanup failure never rolls back a committed move, and affected sessions
cannot begin a new turn in an old kernel after the commit. A later explicit move
supersedes the earlier desired location by revision, so a delayed completion
cannot restore an older choice. New descendants inherit the parent's desired
workspace at their admission.

### Visits and deletion

`PUT /sessions/{session_id}/visits/{visit_id}` accepts an empty object and
counts one deliberate attachment. Repeating the UUIDv7 returns the same count
without incrementing it again. Background refreshes do not create visits, reads
never change opens, and deleted sessions cannot be revived by a visit.

`DELETE /sessions/{session_id}` defaults to `scope=leaf`. It requires the
configuration `If-Match`, an idle session, and no children. `scope=subtree` also
requires the `family_revision` query parameter from the session read. Both
scopes send the observed `family_revision` alongside the configuration `ETag`
when deleting a subtree or moving a workspace. The daemon captures exactly that
membership, prevents new child admission during this operation, interrupts
members, cancels pending inputs, and deletes deepest first.

Deletion returns `200` with `state: "complete"|"partial"`, `deleted_count`,
`remaining_count`, `deleted_ids`, and `remaining` objects containing ID and safe
reason. Counts cover the captured operation. Lists contain up to 200 IDs each
and can shorten further to meet the byte limit, setting `truncated: true`.

Clients refresh the authoritative family or read known deletion tombstones
instead of repeating deletion to page its result. Partial deletion is visible in
the response. Any successful deletion changes the family revision, so a retry
with the old revision cannot broaden the operation or delete new descendants.
The client refreshes and confirms the remaining membership before a new deletion
attempt. Deletion has no automatic replay after transport loss.

## Input admission and outcomes

A new message can include `observed_answer`, the assistant message ID from
`activity.latest_answer.message_id`. The session actor checks that the answer
still awaits a reply, the session is idle, and no input is waiting or being
admitted. A failed check records a 409 `observed_answer_changed` rejection. The
field is part of the input's immutable intent. Repeating an identical request
returns its retained decision, and the input edit endpoint does not accept the
field.

[`operations.gleam`](../apps/albedo/src/albedo/records/storage/operations.gleam)
owns durable admission, delivery, retention, and cancellation.

`PUT /sessions/{session_id}/inputs/{input_id}` uses a client UUIDv7. The body
follows the `InputRequest` union in [OpenAPI](openapi.yaml). Ordinary inputs can
carry `client_id` for echo correlation. ACP prompts instead require the current
attachment token and preserve ordered text and resource-link blocks.

Message, continuation, skill, and command inputs share durable admission. Only a
catalog command declared for input delivery can use that variant. Field
inventories, image limits, and file limits belong to OpenAPI.

### Message attachments and expansion

A message requires nonblank text, an image, or a file. Images accept PNG, JPEG,
and WebP, subject to decoding, dimension, and selected-provider bounds. The
model receives the text, then the images in upload order. The CLI marks where
each attachment appears with `[Image #N]` in the text, or `[Audio #N]` or
`[Video #N]` for a clip, numbered together from 1 in upload order.

Pastes use the same pattern with `[Paste #N, …]` for the Nth paste. The model
receives a paste under 100 lines and 32 KiB in place of its marker, while a
longer paste is saved to `$ALBEDO_HOME/pastes/<session>/<input>-<n>.md` and its
marker names that file. History shows the text as sent with markers intact. The
daemon preserves original upload metadata and the full durable payload, while
provider-specific fitting stays daemon-owned and appears in durable history.

An `images` entry is either inline base64 or `{"upload": id}`, naming bytes the
client sent beforehand with `PUT /sessions/{session_id}/uploads/{upload_id}`.
Admission reads the upload and applies the same checks. Accepting the message
takes the upload, whereas refusing it leaves the upload for another message. An
upload that no message takes expires after a day. See
[raw uploads](../robot-docs/media.md#raw-uploads).

A message can also carry generic `files`, each with a name and base64 data. A
message with only files needs no text. Files require a local workspace because
the daemon saves them on its own host, so a remote workspace rejects them with
`attachment_workspace_unsupported` while keeping images working.
[`uploads.check`](../apps/albedo/src/albedo/records/attachments/uploads.gleam)
checks the workspace, each name, decoding, and the decoded total before
preparation saves any paste or file.

[`uploads.expand`](../apps/albedo/src/albedo/records/attachments/uploads.gleam)
saves each file under `$ALBEDO_HOME/pastes/<session>/`. The saved name combines
the input ID and a content hash, with a short alphanumeric extension retained
when present, and never uses the uploaded filename as a path component. The
model's text gains a system note with each quoted filename and saved path, while
history keeps the text as sent. The user entry's `files` lists each file's name
and decoded size in upload order, without the path or bytes, and entries
recorded without files omit the field. Do not infer attachments from text that
looks like a file label.

Checking before writing is not a transaction, because saves happen during
preparation before admission. The session actor checks the workspace again when
it admits the input, so a workspace that became remote in between still rejects
it. A write failure or that later rejection can leave saved files behind until
the [age-based sweep](../robot-docs/kernel-state.md#saved-pastes-and-uploads)
removes them. A `files` entry in history does not guarantee that the saved bytes
still exist.

For replication, `getHistoryAttachment` takes the entry's ID, `input_id` and
zero-based index in `files`. The input ID guards against a rewind replacing the
row.
[`uploads.read`](../apps/albedo/src/albedo/records/attachments/uploads.gleam)
checks the committed upload name, edit key, size and content hash. A missing,
expired or replaced upload returns 404. Do not substitute a file with the same
name or read a workspace path instead.

### Command inputs and admission decisions

Command inputs prepare a user turn and do not invoke arbitrary management
handlers. Preparation produces content, runs outside the session actor, and
persists the resolved content before transcript consumption. Preparation must be
repeatable without external side effects. An extension that performs effects
exposes its own domain operation instead.

The first accepted `PUT` returns `202` with `Input`. An identical `PUT` returns
the retained admission decision and current delivery state using the original
admission status, while changed intent under the same ID returns
`409 input_conflict`. Echo-only `client_id` does not change identity. File names
and data are part of intent, and a message without files keeps its earlier
intent. To change attachments after a failure, send them under a new input ID.
Lookup happens before current workspace, skill, provider, and queue validation.
Defaults and skill content resolve once, and rejected decisions are durable,
including `429 queue_full`.

`GET /sessions/{session_id}/inputs/{input_id}` returns the known decision even
after session deletion. The input resource separates its admission decision,
delivery state, and turn outcome. Rejected admission retains the original safe
problem and HTTP status. Delivery is `pending`, `committed`, or `cancelled`, and
is `null` for rejection. A continuation has a durable position without a text
row.

`turn` identifies consumed turn membership and any durable terminal outcome:
`running`, `completed`, `interrupted`, `failed`, or `abandoned`. A restarted
daemon marks an unfinished previous run `abandoned` rather than claiming its
external effects completed. One turn can contain several inputs. Its nullable
`outcome` contains separately recorded detail, where `null` means no detail was
recorded. Acceptance means safe storage, and commitment means transcript
consumption. Neither guarantees that the assistant answered or that a tool
effect ran exactly once.

### Inbox queue, retention, and recovery

A waiting input is a row in the session's inbox, beside letters, events, and
completion notices. The inbox holds at most 1,000 waiting rows per session, and
an input that finds it full is rejected with `429 queue_full` (duplicates
consume no slot). Consumption commits transcript rows, images, input delivery
state, turn membership, and the inbox row's delivery in one store transaction.

Failure leaves the input pending, and preparation failure exposes a safe
blocking reason without installing a successful delivery state. Waiting accepted
inputs survive restart. People see, reorder, and drop what waits through the
queue page. See [the inbox](../robot-docs/inbox.md).

Known pending identities and inputs belonging to an unfinished turn never
expire. Retention follows these windows:

- Terminal inputs become terminal when both delivery and the associated turn are
  terminal, and their admission record remains for seven days after that point
  (rejected decisions become terminal at rejection).
- Live sessions retain creation provenance for their lifetime, and deleted
  sessions retain tombstones for seven days.
- Unknown UUIDv7 identities older than seven days return `410 identity_expired`
  and cannot execute, preventing recreation after deduplication records expire.
- Identities more than five minutes ahead return `400 identity_future`.

Known decisions are checked before expiration, and these rules also cover visit
identities.

Recovery queries the same input URI and may resend the exact same `PUT` within
the caller's deadline. `404` means unknown at the time of the read, not safe to
invent another ID. `410` stops automatic recovery and keeps an unresolved UI
row, though a matching durable event can still reconcile that row later.

## ACP sessions and attachments

ACP input and session creation send an attachment token in the
`Albedo-Attachment-Token` header, in addition to the daemon's auth token. The
daemon keeps only a digest of each token in memory, so a restart clears every
attachment. Session creation stores HMAC-SHA256 fingerprints of the editor's MCP
servers, allowing a retried creation to match the original request without the
daemon storing the editor's credentials.

[OpenAPI](openapi.yaml) defines the routes. The
[ACP reference](../robot-docs/acp.md) defines ownership, leases, and recovery.

## Targeted cancellation and interruption

`POST /sessions/{session_id}/inputs/{input_id}/cancel` accepts an empty object
and returns the current `Input` along with one `result`:

- `cancelled` when a waiting input was removed and its cancellation committed.
- `interrupt_requested` when the active turn belongs exclusively to this input.
- `shared_running` when other inputs share the active turn, so the turn
  continues.
- `not_pending` when no waiting or interruptible exclusive work remains.

Every input kind uses the same identity for admission, membership, and cancel.
This operation never interrupts a later unrelated turn, and repeating it reports
the current outcome of the same input without resubmitting that input.

A person's typed message that still waits can be edited in place. Sending
`POST /sessions/{session_id}/inputs/{input_id}/hold` with an empty object holds
the message and returns `lease_ms`. While the hold is active, the session reads
neither that message nor any input queued after it until the hold is released,
lapses, or the edit is saved. Send hold again before the lease runs out to keep
editing.

`POST …/edit` takes a message body like the `PUT`, replaces the waiting message
under the same ID and position, and releases the hold. `DELETE …/hold` lets the
message be read as it was. Both answer `409 input_not_waiting` once the session
reads the message or cancels it.

`POST /sessions/{session_id}/interrupt` takes an observed run or none. With
`through_input_order` and the observed `run_id` (null or omitted when no run was
seen), it cancels still-waiting inputs at or below that order and requests
interruption of exactly that run, leaving newer queued inputs accepted. An
already ended run is reported as ended, and retrying such a request never
interrupts a later run. A `run_id` sent alone requests interruption of that run
and cancels no waiting input. With an empty body, the session stops whatever
runs when it handles the request and every input accepted by then; a client that
only mirrors a person's stop needs no read first, but a retry of an empty
request can stop a later run. Acceptance of an interrupt request does not mean
all external tools stopped.

The result contains `run_id`, `state: "requested"|"already_ended"`,
`cancelled_input_ids`, and `warnings`. Interruption prevents new inputs from
joining the captured run. Live status reports `interrupting` until the run ends,
and a run waiting out a provider retry backoff ends at once instead of finishing
the wait.

## Human shell commands

[`http_shell_commands.gleam`](../apps/albedo/src/albedo/http/sessions/http_shell_commands.gleam)
adapts the
[shell-command owner](../apps/albedo/src/albedo/records/commands/shell_commands.gleam).

The shell resource is separate from inputs and never starts a model turn.
`PUT /sessions/{session_id}/shell-commands/{command_id}` accepts
`{"command":"..."}` with a client-generated UUIDv7. Admission precedes spawn.
Replaying the exact same command returns its original resource before mutable
checks, whereas different bytes return `409`. A session permits one running
command and 32 uncommitted outcomes. Admission also caps aggregate pending
snapshot reservations at 512 KiB (JSON-escaped command bytes plus 12 KiB per
record for preview and metadata), so large commands can reach capacity sooner.
Commands contain 1 to 16,384 UTF-8 bytes without NUL, and remote workspaces are
refused explicitly.

`PUT` and `GET` on the command URI, and `POST` on its `/stop` resource, return
the current shell-command envelope defined in [OpenAPI](openapi.yaml). A nonzero
process exit is still a completed command. Exit code, error, and committed
history position can be null.

Calling `/stop` requests process-group cleanup, and the response can still
report running until cleanup is confirmed. Output reads use UTF-8 byte offsets
and return complete code points. An offset inside a code point or outside the
captured output is invalid. Reaching the current cutoff does not prove a running
command has finished.

Output capture is bounded and reports truncation. Every envelope, whether from a
direct read, a session snapshot, or a `shell_command` event, carries only the
first 4 KiB as `output`, so clients use the output-paging operation for the
complete retained prefix rather than assuming a preview is complete. The capture
strips terminal control sequences, including character-set designations, before
storage.

Session reads, resets, and `shell_command` events carry uncommitted outcomes.
After idle commitment, a history entry of kind `shell_command` carries the
canonical outcome. Reconcile by command identity and history position.
Completion does not admit a new model input.

The model receives a labeled human command and outcome with a bounded output
excerpt, not a fabricated tool invocation. The read-only `output.read_shell`
binding pages retained output for that session.

## Side questions

[`http_side_questions.gleam`](../apps/albedo/src/albedo/http/sessions/http_side_questions.gleam)
adapts the
[side-question owner](../apps/albedo/src/albedo/records/side_question.gleam).

Capability `side_questions: 2` provides three operations, each using a client
UUIDv7 identity and returning `{side_question}`:

- `PUT /sessions/{session_id}/side-questions/{question_id}` with `{question}`
  starts a side-question exchange. Replaying the same question returns the
  current exchange, a changed question conflicts, and another running exchange
  returns a busy conflict. An unprepared session with no transcript history
  refuses admission, whereas an unloaded session with history loads on demand
  and prepares context.
- `PATCH /sessions/{session_id}/side-questions/{question_id}` with `{dismissed}`
  records whether the exchange's card is dismissed across views and reloads.
- `POST /sessions/{session_id}/side-questions/{question_id}/cancel` with an
  empty body cancels the running exchange.

Exchanges persist in `session_side_questions` across restarts. An in-flight
`running` exchange comes back `failed` after restart, and rewinding past
`checkpoint` or deleting a continuation clears stale state. No `GET` is needed
because session resources, reset snapshots, and `side_question` events carry the
exchange, including `dismissed` and nullable answer, error, and continuation
session ID.

Identified session creation accepts
`{kind: "side_question", source_session_id, side_question_id, name: null}`.
`side_question` creation copies the captured committed prefix and appends the
question and answer atomically without invoking a provider. One exchange permits
one continuation identity. Existing creation receipts and `412` preconditions
keep retries valid after the source exchange is gone.

## Related guides

- [API overview](http-api-design.md)
- [HTTP streams and recovery](http-streams.md)
- [Extension HTTP behavior](http-extensions.md)
- [Change the HTTP API](contributing-api.md)
