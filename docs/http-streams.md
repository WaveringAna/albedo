# HTTP streams and recovery

This reference describes session replay and collection invalidations.
[OpenAPI](openapi.yaml) defines event variants and payload bounds.
[HTTP API behavior](http-api-design.md) defines common HTTP rules.

## Event socket

Clients follow live state over one transport, the multiplexed `GET /events`
WebSocket.
[`http_events.gleam`](../apps/albedo/src/albedo/http/events/http_events.gleam)
owns the socket and its follows, and
[`event_command.gleam`](../apps/albedo/src/albedo/http/events/event_command.gleam)
parses the commands a client sends. [OpenAPI](openapi.yaml) `getEvents` defines
the frames. The daemon has no other live stream route.

A client subscribes each follow under its own key. A `session` follow watches
one session, and a `sessions` follow watches the session list. The daemon
answers each batch as `{key,batch}`, ends a follow with `{key,end:true}`, and
refuses a command with `{key,failure}`. One socket holds at most 64 follows.

## Session watch

[`http_session_stream.gleam`](../apps/albedo/src/albedo/http/sessions/http_session_stream.gleam)
reads a session follow's batches and acknowledges delivery. The
[session actor](../apps/albedo/src/albedo/session.gleam) captures live state and
replay position.

A `session` follow names `session_id`. Initial attachment omits
`after_generation` and `after_seq`, while reconnect sends both from the last
fully consumed batch. `after_seq` and `tail` are JSON integers. `tail` applies
when a snapshot is needed. JSON reads on `GET /sessions/{session_id}` return the
same cursor pair for subsequent attachment. A successfully installed JSON
session snapshot counts as the initial reset, so its cursor can seed the follow
after the snapshot callback succeeds. Without an installed snapshot, the client
omits the cursor and requires a reset.

A batch uses this envelope. `snapshot` appears only with a leading reset.

```json
{
	"generation": "J6kYj6IGcXyP3eMIp-WL3A",
	"cursor": 42,
	"events": [
		{"type": "reset", "data": {"reason": "initial"}}
	],
	"snapshot": {
		"id": "019a0000-0000-7000-8000-000000000001",
		"history": {"items": [], "older": null, "newer": null, "high_water": 0},
		"current_progress": [],
		"pending_inputs": []
	}
}
```

The example shows the relevant snapshot fields. A real snapshot is the complete
`Session` representation defined in [OpenAPI](openapi.yaml). `generation` is a
nonempty base64url 128-bit random identity created by the session actor
initializer, and `sequence` is a nonnegative integer in that generation. An
empty batch carries both values and an empty `events` array, and does not
advance the event sequence. The batch JSON is authoritative, and the batch
cursor is the only resume position.

The session checks generation equality before consulting numeric replay bounds.
Missing or different generation, or an unavailable sequence, requires a durable
snapshot reset. A malformed cursor component refuses the follow with
`invalid_request`, while a well-formed future or evicted cursor resets. The
replay buffer retains at most 256 events or 992 KiB, whichever bound is reached
first. The daemon represents an oversized event by bounded history references.

### Reset capture and active output

Registration and state capture serialize with session publication. A reset
captures state, bounded current progress, pending ownership, and the replay
cursor together, then loads history through the captured durable high-water
mark.

A reset also captures ordered `active_output` segments. Their inline text or
signed content references include the complete unfinished prefix at that cursor,
including output evicted from the replay buffer. Text and thinking share a 64
KiB encoded inline budget. Spill references fix their byte cutoff and remain
readable for 15 minutes even when the response commits during hydration. Content
reads retain the original `snapshot` query while following `next`, and
continuations cannot extend the original snapshot's lifetime. Expiration returns
`410 active_output_expired` and requires a fresh session snapshot.

Capture publishes any pending coalesced progress or activity before choosing the
cursor. Live-state changes advance the actor sequence, so one cursor cannot
identify conflicting status, progress, or activity replacements. Events after
that cursor remain eligible for replay. Slow snapshot loading cannot silently
skip an evicted interval. When an interval is evicted during loading, the
subscription resets again or closes with failure. Transcript loading failure
emits a failure control event, closes the stream, and never installs a
successful replacement cursor.

### Client delivery and reconnection

Client delivery follows these rules:

1. Validate the complete batch, generation, sequence, and known event fields.
2. Require a leading reset on first attachment or a generation change.
3. On reset, replace visible recent history, pending state, and live progress.
   Stage full active-output hydration before installing the replacement. Restore
   history and the captured prefixes before delivering later deltas. Clear
   partial arguments and transient text from the previous stream.
4. Deliver all events in order. Same-generation replay cannot regress the
   sequence without a reset.
5. Save generation and sequence together only after every callback succeeds.

EOF and transient failures retain the last consumed pair, while explicit
recovery and cancellation clear it. A generation change with reset is ordinary
recovery, whereas a change without reset is a protocol failure. The client can
attempt one cursor-free recovery, and a second protocol failure is shown to the
user.

Reset history is authoritative for its covered window. Previously loaded older
history remains accessible by durable positions and is deduplicated by entry ID.
Reset replaces daemon-derived views while preserving local drafts and unresolved
creation or input handles, reconciling them only by matching identities.

## Session events and progress

Each event has `type` and `data`, its typed body. A published session event also
has `sequence`, its position in the generation. Control events (`reset` and
`failure`) have no sequence. Session identity is implicit in the follow. Events
within a batch are ordered, while follows of different sessions carry no
cross-follow ordering guarantee. A failure control event appears alone, without
a snapshot, and ends the follow even before attachment succeeds. Clients never
treat a failure control event as a successful reset.

For example, an incremental batch appends text:

```json
{
	"generation": "J6kYj6IGcXyP3eMIp-WL3A",
	"cursor": 43,
	"events": [
		{
			"type": "text",
			"sequence": 43,
			"data": {"run_id": "run-1", "message_id": "message-1", "text": "Hello"}
		}
	]
}
```

Incremental event sequences increase contiguously from the requested cursor. The
batch cursor is the last published event represented by the batch. Clients apply
a batch atomically to local state or deduplicate already delivered events by
generation and sequence. Atomic application or deduplication prevents duplicate
events when an earlier callback succeeds and a later callback fails before the
batch cursor is saved.

`SessionEvent` in [OpenAPI](openapi.yaml) is the published event union. Control
events use the reset and failure schemas. Shell-command, side-question, kernel,
and glance updates are part of the current contract alongside text, progress,
and input outcomes.

The [Go event decoder](../cli/internal/daemon/session_stream.go) validates known
variants. [Human shell commands](http-sessions.md#human-shell-commands) and
[side questions](http-sessions.md#side-questions) explain their identities and
reconciliation rules.

### Live text and thinking

The session publishes the first text or thinking delta after a quiet interval at
once and holds later ones, merging consecutive deltas of one block into one
event when the interval ends. Any other event publishes the held deltas first,
so order is kept. The transport also merges the deltas of one provider read, so
a client counts neither events nor deltas as tokens.

The interval follows the session's live output mode: the configuration's
`live_output`, or the `ui` settings' `live_output` when that is null.

- `stream` holds deltas for one 16 ms frame.
- `capped`, the default, does the same until a block streams faster than about
  200 tokens a second, measured as about 4 bytes a token over the block's last
  second. It then holds deltas for a second, a slow preview, until the block
  drops under about 150 tokens a second.
- `off` publishes no text or thinking events. The reply appears when its
  `message` event commits it, and tool progress stays live. A block that had a
  delta under `off` stays unpublished after a switch to another mode; the next
  block, or a retry, streams.

A reset snapshot's `active_output` holds the whole unfinished block under every
mode.

### Provisional output and family mail

Assistant text and reasoning are provisional until committed. Clients reconcile
completed entries by stable identity, including every bounded chunk of a long
provisional segment. Canonical text and thinking publication precedes its commit
marker, and clients replace provisional chunks together with that publication.
`replaces_all_live` also clears fragments omitted from bounded backfill after a
storage failure. Generation, model step, and attempt separate live identities.
Model retry can end an attempt without creating another user input.

Session `note` events carry only `origin` and `text`. Family mail identities
travel on collection `mail` events as
`{ "mail_id": ..., "sender_session_id": ..., "receiver_session_id": ..., "kind": ..., "bytes": ... }`.
`sender_session_id` is null for external senders. `kind` is `task`, `request`,
`message`, `result`, `unreviewed`, `webhook`, or `event`.

A `request` requires a reply, an `event` carries an external-channel message,
and `unreviewed` is an answer forwarded after a child ended without replying.
`bytes` counts the UTF-8 message body. A null sender also includes a bounded
`sender_label`, such as a hook name, of at most 100 Unicode scalar values and
400 UTF-8 bytes. The agent view animates these identities without interpreting
note text.

### Tool call progress and durable notices

Progress identifies the call, its generating or running phase, and an intent
derived from declared metadata or execution evidence. Unknown intent remains
valid. The daemon does not parse Python to invent a label, and clients do not
accumulate arguments to infer behavior.

Calls interleave by `call_id`. Identity changes across actor lifetimes, runs,
provider steps, retries, and output indexes. Preview updates replace the latest
window. `offset_scalars` counts decoded source Unicode scalars before that
window, including newlines, rather than JSON escapes, bytes, grapheme clusters,
or terminal columns.

OpenAPI defines preview and event bounds. Excess generating calls disable
previews for that attempt while execution continues. A call that starts running
past that limit disables previews the same way and keeps its running progress.
Full arguments and results remain in durable history.

First appearance and transition to running publish immediately, while other
preview updates coalesce over 100 ms. Attachment captures updates awaiting
publication. Completion, cancellation, failure, retry, and reset clear obsolete
previews. Argument parsing occurs once per provider fragment, before subscriber
delivery. Full tool arguments and results remain durable. Clients require
capability `tool_progress: 1` and do not reconstruct tool arguments on their
own.

Both `message` and `tool` events carry only lightweight pointers (`entry_id`,
`position`, and identity/status metadata) rather than repeating full history
bodies on the live stream. Clients clear live progress using `progress_call_id`
or `replaces_live_ids` and read authoritative durable entries from
`GET /sessions/{id}/history`. See
[`events.gleam`](../apps/albedo/src/albedo/observation/events.gleam).

## Collection watch and overload

[`http_events.gleam`](../apps/albedo/src/albedo/http/events/http_events.gleam)
subscribes through the bounded
[bus](../apps/albedo/src/albedo/platform/bus/bus.gleam).

A `sessions` follow watches the session list, including child sessions. It sends
invalidations, not transcripts or duplicate full argument payloads. Its first
batch contains `ready` and `reset`, requiring an authoritative collection read.
No cursor or replay promise applies to this follow.

The web client and the [Go client](client-api.md#live-follows) both follow over
the socket. A client that cannot keep up with one follow ends that follow and
resumes it from its last fully consumed cursor, as after a daemon overflow.

```json
{
	"events": [
		{"type": "ready", "data": {}},
		{"type": "reset", "data": {"reason": "initial"}}
	]
}
```

An incremental batch contains `invalidate` events with resource URLs and
affected session IDs, plus bounded `activity` replacements for visible agents.
An activity event has this typed body:

```json
{
	"type": "activity",
	"data": {
		"session_id": "session-1",
		"cursor": {"generation": "J6kYj6IGcXyP3eMIp-WL3A", "sequence": 10},
		"status": {"phase": "idle", "run_id": null, "interrupt_requested": false, "blocking_reason": null},
		"current_progress": [],
		"activity": {
			"lines": [],
			"output_scalars": 0,
			"output_utf8_bytes": 0,
			"observed_at": "2026-10-02T14:00:00Z",
			"latest_input": null,
			"latest_answer": null
		}
	}
}
```

Status, current progress, activity, and cursor are captured together and replace
the row's live state together. The cursor matches the summary cursor, so
separate updates cannot share a cursor while replacing only one of those fields.

For a block of text or thinking, the session sends the first activity
replacement immediately. Once a second it sends the latest replacement if the
block has advanced. A block change, a session snapshot, or any other session
event flushes the last pending replacement first. The session omits replacements
when only the cursor and `observed_at` change. Activity updates can therefore
skip session sequence numbers. The [session follow](#session-watch) still
carries every published event in order.

For paired sockets, the first queued collection event starts a 100 ms window.
The socket sends the queued rows together, in order, so they share a compressed
frame. The window does not restart on new arrivals. It leaves the initial
`ready` and `reset`, session events and unpaired sockets on immediate delivery.
The same queue and overflow limits apply during the wait.

Collection `mail` events carry the mail metadata described above, without
message text. Peer labels come from session summaries, and unknown peer IDs
trigger a metadata read. These animation events have no replay guarantee. Scope
filters cover both entry and removal, including a workspace change moving a row
out of the filter. The daemon invalidates the scope when it cannot resolve
membership cheaply or safely.

A client subscribes, waits for `ready`, and then reads authoritative JSON pages.
Changes during loading leave the view dirty and cause another refresh. Activity
replacements arriving during that read are applied afterward by their
per-session generation and sequence. Equal or older sequences cannot overwrite a
newer row, and an actor-generation mismatch requires refreshing that row. This
merge produces a current view without claiming an atomic snapshot across actors.
Reconnect always repeats the readiness and refresh flow.

The bus queue holds at most 256 events and 1 MiB per subscriber. Mailboxes carry
at most one outstanding wake, never full payloads. Publication uses bounded
nonblocking admission. Session follows read the existing replay buffer rather
than maintaining additional payload queues. Progress and display events have
independent payload bounds.

At overflow, the `sessions` follow sends an `overflow` batch, then its end
frame. The end of the follow or of the socket alone also requires a refresh,
because delivery of the final marker cannot be guaranteed to a stalled reader.
The client refreshes by resubscribing, waiting for `ready`, and reading the
authoritative tree, status, progress, and glances rather than appending new
state to an obsolete graph. Disconnect and failed writes release the
subscription and its queue.

The socket sends a `{"type":"pong"}` keepalive every 15 seconds, and answers
each client ping the same way. A write to a stalled socket fails after a
1-second send timeout, which closes that socket. Publication never awaits
subscriber socket writes. Each socket writes from its own process, so a stalled
reader cannot retain an unbounded mailbox or force another socket's writes to
wait behind its own. Reverse proxies must pass WebSocket upgrades. History,
images, and large extension results remain bounded HTTP reads, not unsolicited
stream data.

## Related guides

- [API overview](http-api-design.md)
- [Session lifecycle and recovery](http-sessions.md)
- [Extension HTTP behavior](http-extensions.md)
- [Change the HTTP API](contributing-api.md)
