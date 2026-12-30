# Session attachment

A daemon session actor owns the live state of a conversation and coordinates
submissions, observation, and kernel lifecycle. Durable conversation data lives
in the store. [`session.gleam`](../apps/albedo/src/albedo/session.gleam) defines
the actor messages and public calls. [The harness runtime](runtime.md) owns the
prepared composition and kernel.

## Session search

[`session_collection`](../apps/albedo/src/albedo/session/registry/session_collection.gleam)
selects a [collection page](../docs/http-sessions.md#collection-reads) in one
snapshot. For a search of at least three Unicode scalars,
[`session_search`](../apps/albedo/src/albedo/session/registry/session_search.gleam)
merges metadata matches with transcript matches. It reads
[indexed candidates and pending rows](../apps/albedo/src/albedo/records/storage/transcript/transcript_rows/sql/search_rows.sql)
in descending sequence order. It applies the collection filters and cursor
before reading
[bounded batches of payloads](../apps/albedo/src/albedo/records/storage/transcript/transcript_rows/sql/search_payloads.sql).

The [trigram index](agent-sessions.md#messages-and-resources) has no positions.
Confirm the literal text against the same
[rendered row](../packages/albedo_sdk/src/albedo_sdk/search.gleam) the
transcript tools read. Keep the best page and one more match in collection order
across batches. An old transcript row can belong to a recently active session.

## Activity lifecycle

[`turn.Activity`](../apps/albedo/src/albedo/records/turn.gleam) has three
constructors: `Resting`, `Interrupted`, and `Running(Run)`. When an actor loads
a session in the
[coordinator](../apps/albedo/src/albedo/session/actor/coordinator.gleam), an
`Idle` durable stage enters `Resting`, while any non-`Idle` stage enters
`Interrupted`.

```mermaid
stateDiagram-v2
    [*] --> Resting : load with Idle stage
    [*] --> Interrupted : load with non-Idle stage
    Interrupted --> Resting : resume posts restart notice or fails
    Interrupted --> Running : start worker
    Resting --> Running : start worker
    Running --> Running : open, commit stage, cancel latch, or compaction progress
    Running --> Resting : opening commit fails, run finishes, or worker exits
```

`Turn`, `Compaction`, `Background`, and `Summary` are variants of `turn.Work`
carried inside `Running(Run)` in
[`turn.gleam`](../apps/albedo/src/albedo/records/turn.gleam), not separate
`Activity` states. Quietness is an atomic latch on the active run (`turn.quiet`,
`turn.unquiet`, `turn.quieted`) rather than an `Activity` constructor. Actor
`turn.Interrupted` marks a loaded session whose prior run did not finish cleanly
and is distinct from durable
[`operations.Interrupted`](../apps/albedo/src/albedo/records/storage/operations.gleam),
which records a cancelled turn's terminal `TurnState`. See
[`session_turn.gleam`](../apps/albedo/src/albedo/session/turns/session_turn.gleam)
and
[`session_run.gleam`](../apps/albedo/src/albedo/session/work/session_run.gleam).

## Submissions and cancellation

Every submission is stored in the session's [inbox](inbox.md). For non-person
submissions, `mail.register` notifies the actor after the commit, whereas a
person's input enters through `session.admit_durable` on the actor. The actor
checks workspace readiness and coordinates turn preparation and kernel
acquisition.

The actor uses the inbox itself as its queue and holds only the rows taken by
the running turn. It reads waiting rows from the inbox when a row arrives, when
a turn ends, at each turn step, and when the session loads.

`session.cancel_input` and `session.interrupt` are separate operations.
Likewise, `session.hold_input` and `session.edit_input` are separate operations
that let a person fix a waiting message
([inbox](inbox.md#editing-a-waiting-message)). The actor also handles shell
commands and side questions through separate messages. See
[`session.gleam`](../apps/albedo/src/albedo/session.gleam),
[`session_submission.gleam`](../apps/albedo/src/albedo/session/work/session_submission.gleam),
and
[`session_run.gleam`](../apps/albedo/src/albedo/session/work/session_run.gleam).

A session retains the runtime reservation for preparation or kernel acquisition.
When cancellation removes the last parked turn needing that work, it withdraws
the reservation. Other parked commands keep it alive. Completion messages carry
a local request generation, so a cancelled request's late reply cannot clear a
newer request. Runtime admission, shared requester lifetime, and cleanup bounds
are described in [runtime admission](runtime.md#admission-and-worker-lifetime).

ACP cancellation has an additional attachment authorization check at the actor
transition. See [ACP](acp.md) and
[`acp_session.authorize_cancellation`](../apps/albedo/src/albedo/assembly/acp/acp_session.gleam).

### Worker memory

[`session_run`](../apps/albedo/src/albedo/session/work/session_run.gleam) sets
`max_heap_size` to 2 GiB (268,435,456 words on a 64-bit VM) on each turn,
compaction, summary and background worker. The provider stream helper and the
helper for titles and side questions each get a separate limit. Spawned
processes do not inherit it.

At garbage collection the VM counts referenced binaries and heap space,
including the space needed to copy live terms. It logs
`maximum heap size reached` and kills the process if the total exceeds the
limit. A linked stream helper and its worker exit together. The session reports
a failed turn and can accept another message. A `killed` exit alone does not
identify the cause.

This check cannot stop a single allocation before collection or a large copy
into another process. Spawning the stream helper copies the request and
callbacks before the helper runs.
[`turn_lifecycle_test`](../apps/albedo/test/albedo/session/turns/turn_lifecycle_test.gleam)
checks the helper's heap after a long turn with tool images.

## Attached files

[`http_sessions.input`](../apps/albedo/src/albedo/http/sessions/http_sessions.gleam)
checks the input's durable intent before preparation and admits it with
`session.admit_durable` afterward. Preparation expands pastes and attached files
before admission.
[`uploads.gleam`](../apps/albedo/src/albedo/records/attachments/uploads.gleam)
validates the files, saves them for a local workspace, and adds their paths to
the model's text only. The session actor checks the workspace again when it
admits the input. The display text stays as submitted. The submission keeps each
file's name and decoded size as history metadata, without the path or bytes. See
[input admission](../docs/http-sessions.md#input-admission-and-outcomes) for
retries and errors, and
[saved pastes and uploads](kernel-state.md#saved-pastes-and-uploads) for
retention.

## Observation and streams

A `Cursor` contains a generation and sequence. `session.read` returns a page of
events and may include a capture. Watchers register with `watch`, acknowledge
delivery with `consumed`, and unregister with `unwatch`. These interfaces are
defined in [`session.gleam`](../apps/albedo/src/albedo/session.gleam).

[`http_session_stream.gleam`](../apps/albedo/src/albedo/http/sessions/http_session_stream.gleam)
sends a snapshot and a `reset` event when a client first attaches, the
generation changes, or replay is unavailable. A snapshot that exceeds the
response budget produces `snapshot_too_large`. A stopped session has no next
batch. Consumers must handle resets and stream failures rather than assume every
event remains replayable.

### Live output pace

[`session_state.emit`](../apps/albedo/src/albedo/session/session_state.gleam)
holds text and thinking deltas and publishes them merged, as
[HTTP streams](../docs/http-streams.md#live-text-and-thinking) describe. How
long it holds them follows the session's live output mode,
[`live_output.effective`](../apps/albedo/src/albedo/platform/settings/live_output.gleam):
the session's own choice (`session_state.live_output`, saved in the `sessions`
row's `live_output` column) or the home's default from the `ui` settings group.
[`output_pace`](../apps/albedo/src/albedo/observation/output_pace.gleam)
measures each streaming block, a reply's thinking or one of its text parts, and
returns the interval and whether the block is published at all. It counts the
bytes after the first delta still in its one-second window over the time since
that delta, so a steady stream measures its own rate rather than one delta more.
A retry reuses the run and message ids, so `session_progress` starts the pace
afresh at a `Retry`.

The mode is read at every delta, so a configuration patch or a settings save
takes effect mid-turn without a restart. Once a block has had a delta under
`off` it stays unpublished until it ends, because a watcher that missed part of
it cannot append to it. The frame timer's `PublishOutput` goes through
`session_state.publish_due`, which ignores a message from a timer cancelled too
late while a newer one is armed. Under every mode, `flush_output` still folds
each held delta into the [active output](#active-output-and-crash-salvage), so
captures, salvage and the commit read the whole block. Tool progress and every
other event publish as before.

## Loaded sessions and unloading

The session actor can prepare a composition without a kernel and request a
kernel when work needs one. It can release an idle kernel and unload session
state. [`session.gleam`](../apps/albedo/src/albedo/session.gleam) defines these
transitions, including `AcquireKernel`, `Release`, and `Unload`. Each release
the actor carries out writes `kernel released: session <id> pid <pid>` to
`daemon.log`. The [performance harness](perf.md#kernel-measurement-boundaries)
matches that line to tell a release from a crashed kernel. Durable history and
live actor state are separate, so unloading a session does not delete the
conversation.

Before releasing a kernel, the session
[saves its namespace](../apps/albedo/src/albedo/session/history/session_namespace.gleam).
If the save fails, the kernel stays. Automatic release also waits if the save
would lose retained output or the job book.

Some values, such as a `re.Match`, cannot be pickled. During a turn, those
values keep the kernel alive while it waits for the model. Between turns the
usual idle timer applies. On restore, the model sees which names were skipped.

## History and recovery

The actor exposes `rewind` and history capture operations.
[`history.gleam`](../apps/albedo/src/albedo/records/history/history.gleam) owns
durable forks and rewinds, running each in a single store transaction. Read-only
history folds, boundary snapshots, and session metadata reads live in
[`sdk/history`](../packages/albedo_sdk/src/albedo_sdk/history.gleam), which
daemon and extension readers share. Their statements run in core through typed
operations carried by the store
([core table operations](extensions.md#core-table-operations)).
[`session_rows`](../apps/albedo/src/albedo/records/storage/sessions/session_rows.gleam)
reads the `sessions` table, and
[`transcript_rows`](../apps/albedo/src/albedo/records/storage/transcript/transcript_rows.gleam)
reads the transcript. Core code that already holds a connection calls them
directly, such as `session_rows.read_info` and `transcript_rows.snapshot`. The
SDK history fold and the daemon's transcript loader both read bounded pages
through `transcript_rows.sources`. The stored row format lives in
[`sdk/transcript_codec`](../packages/albedo_sdk/src/albedo_sdk/transcript_codec.gleam).

A daemon restart resumes a session left at stage `model` or `tool`: the session
stores a restart notice at the front of its [inbox](inbox.md) and opens a turn.
Two kinds of session are marked `interrupted` instead and wait for their next
input: an editor's, whose editor sends a new prompt, and one whose turns an
[external agent](acp-client.md#restart) runs, since only that agent could
continue the turn.

### Transcript writes and followers

Transcript writes stay in
[`conversation.gleam`](../apps/albedo/src/albedo/records/history/conversation.gleam).
When tool results settle into order,
[`settlement`](../apps/albedo/src/albedo/records/history/settlement.gleam)
stages the position map in a temporary table on the writer's connection. The
move updates transcript positions and their metadata in one transaction and
drops the map before returning. Rollback also removes the map.

A turn's commit inserts each row with `calls_indexed` and `summary_indexed`
already set, and writes the row's call and preview metadata in the same
transaction. Setting the marks in a later update would write a page of the
`transcript_entries_pending` index on every commit. A fork also inserts marked
rows. Other writers insert unmarked rows, and `index_entry_in` writes a row's
metadata and then sets its marks. Startup indexes the rows still unmarked.

[Forks and rewinds](../apps/albedo/src/albedo/records/history/history.gleam)
scan the transcript in pages. A rewind saves the preview and pending calls at
the cut, then continues the scan to the end for the archive. The fork uses the
same temporary position map as settlement to copy indexed calls, submission
events and continuation markers in bulk. It rebuilds missing call indexes for
unmarked rows and copies cell traces in batches through the public trace filter.
The archive retains every image reference, so a rewind skips image collection.

Extensions that index transcript rows by position follow a fork or a cut through
[`FollowPlugin`](plugins.md#daemon-contributions) inside that transaction. A
follower's error rolls back the fork or rewind. Callers pass
`runtime.followers`, which holds every declared extension's followers regardless
of whether the extension is enabled for the session or quarantined.

### Compressed payloads

Read `transcript_contents.body` for the stored bytes. The
[view](../apps/albedo/src/albedo/records/storage/migrations/conversation_columns/sql/install_payload_pool.sql)
resolves a shared body or returns `transcript.payload` for an inline row.
`transcript_codec.stored_row` returns the original packed bytes. Its decoders
accept plain rows, zstd frames and frames with the versioned
[transcript dictionary](../packages/albedo_bytes/src/albedo_bytes/packed/transcript_dictionary.gleam).
Never change the bytes of an existing dictionary. A damaged frame is an invalid
row.

- **Writes.** Use `transcript_codec.store` and save both returned columns. A
  replacement sets `payload_id` to NULL. A shared row has an empty inline
  payload, a local pool id and a non-null `raw_bytes`. The last reference to go
  deletes the body. The first surviving reference accounts for its stored size.
- **Sizes.** `raw_bytes` is the size the frame decodes to. Use
  `COALESCE(raw_bytes,length(payload))` for page budgets and inline limits.
- **Scans.** Image and upload indexes use raw tags. `store` leaves a row inline
  and uncompressed if its bytes or frame contain `stored_data`, `user_image` or
  `inline_data`. Other content scans must also check compressed candidates after
  decoding, as the search window does.

The [codec](../packages/albedo_bytes/src/albedo_bytes/packed.gleam) tries the
fixed dictionary on rows from 64 bytes through 128 KiB, and ordinary level 1
zstd from 512 bytes through 64 MiB. The smallest candidate must save at least 16
bytes.
[Forks and rewinds](../apps/albedo/src/albedo/records/history/history.gleam)
share compressed bodies of at least 128 stored bytes across the copied prefix.
If a previous version still occupies the source sequence's pool slot, the new
bytes stay inline. A
[move](../apps/albedo/src/albedo/records/transfer/codec.gleam) sends the
resolved bytes and a null pool id. A receiver without the new column refuses the
transfer before importing it.

The
[upgrade](../apps/albedo/src/albedo/records/storage/transcript/transcript_payloads.gleam)
revisits old frames as well as plain rows. It shares byte-identical frames with
the same timestamp and decoded size. It commits pages of at most 512 rows and
about 4 MiB, always taking at least one available row. Freed pages stay in the
database file until `albedo storage prune --vacuum`.

### Encrypted replay expiry

The
[maintenance sweep](../apps/albedo/src/albedo/session/registry/maintenance.gleam)
checks unloaded sessions for Responses reasoning rows at least seven days old.
It keeps summaries, messages, tool calls and results. See
[what the next provider request sends](provider-requests.md#encrypted-reasoning).
This is a minimum age, not a deletion deadline. A loaded session keeps its blobs
until it unloads. A row behind a younger one can wait longer. Rows with no
timestamp or a clock more than a day ahead are skipped.

[Replay expiry](../apps/albedo/src/albedo/records/storage/transcript/replay_expiry.gleam)
checks up to 64 rows or about 2 MiB per page, with a one-second budget checked
between pages. The daemon saves a position per session and rechecks the bytes
and session ownership before writing. A move starts its own scan on the target.
Replacements invalidate cached prefixes and queue the row for text indexing.

### Active output and crash salvage

Turn completion and salvage have separate paths in
[`session.gleam`](../apps/albedo/src/albedo/session.gleam) and
[`session_salvage.gleam`](../apps/albedo/src/albedo/session/work/session_salvage.gleam).
[`active_output.gleam`](../apps/albedo/src/albedo/observation/active_output.gleam)
and
[`active_output_store.gleam`](../apps/albedo/src/albedo/records/storage/active_output_store.gleam)
keep a block of provisional text or thinking in memory while it streams and
write it once it ends: when the next block starts or a call's arguments begin.
Nothing reaches the disk per delta, to spare the drive. Inline blocks go to
`$ALBEDO_HOME/active-output/draft-<session>.json`. A segment that outgrows the
64 KiB inline budget spills once to `.meta` and `.data` files, and its later
bytes are appended when the block ends or a capture needs them. The commit at
the end of each response is the durable record, so a daemon crash loses only the
block that was still streaming.

When loading a non-idle session,
[`session_salvage.recover_crashed`](../apps/albedo/src/albedo/session/work/session_salvage.gleam)
commits any recovered text and thinking matching the transcript's current
`high_water` as an unfinished assistant row within the 15-minute `lease_ms`
retention window. Persistence and recovery can fail, so callers must handle the
returned results rather than infer success from a requested transition.

### Repeating text

A model can get stuck writing the same few characters until it reaches its
output limit.
[`runaway.gleam`](../apps/albedo/src/albedo/agent/model_loop/runaway.gleam)
watches the text and thinking of each stream and stops it once its last `text`
bytes are one unit of at most 64 bytes repeated. `text` is a setting in the
`repetition` section, 2048 by default, and `-1` turns the watch off. Call
arguments are not watched, because code and data may repeat on purpose.

The stopped call fails with `types.Looped`. On the first loop of a step,
[`retry_stream`](../apps/albedo/src/albedo/agent/model_loop/loop/retry.gleam)
discards the reply. None of its tool calls ran. The turn commits only a
[note](../apps/albedo/src/albedo/agent/model_loop/model_request.gleam) telling
the model not to continue the repeated text, then retries from that note. The
note stays in the transcript because removing a message before a signed thinking
block can make
[Claude reject the next request](https://platform.claude.com/docs/en/models/opus-5-6/migration-guide#keep-earlier-turns-unchanged).

On a later loop of the same step, salvage commits the reply through the first
copy of the repeated text (`runaway.trim`), followed by the same instruction.
Salvage trims the same way when a stop or a failure ends the turn on repeats.
For a broken stream without a loop, the note asks the model to continue.

### Empty replies

If a completed turn has no visible reply or tool call and the turn requires a
reply, the [model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam)
discards that response and commits a note asking for an answer or a tool call.
The note stays before the retry's answer for the same reason as a
[repetition note](#repeating-text). A second empty reply ends the turn with an
error.

### Status phase and safety halts

A session's status phase
([`session_activity.status`](../apps/albedo/src/albedo/observation/session_activity.gleam))
is `idle` only when nothing it already accepted is about to run. While the actor
boots a kernel, resets a moved workspace, holds a failure, or has sent itself
the start of a queued turn that it has not handled yet
(`session_state.start_pending`), the phase is `preparing`. Clients and tests may
wait for `idle` to mean that every admitted input has run. Start a queued turn
through
[`session_state.queue_start`](../apps/albedo/src/albedo/session/session_state.gleam),
not with a bare `StartQueued` send.

When a turn ends with a provider `ContentRefused` refusal, such as OpenAI's
cybersecurity-risk refusal decoded in
[`albedo_openai/refusal`](../packages/albedo_openai/src/albedo_openai/refusal.gleam),
the actor records `safety_halted` for the current
`(provider, model, cyber_access)` tuple. It halts automatic wakes (`Mail`,
`JobWake`, and `IsolatedEvent`) to avoid retrying the same refused request. The
[turn handler](../apps/albedo/src/albedo/session/turns/session_turn.gleam)
reports the failure to outstanding requesters. If the child's parent or the
peer's starter isn't already a requester, it gets a separate `Stopped` notice
without the provider's text or the agent's last message. Waiting mail stays in
the inbox until one of these changes clears the halt:

- the model, provider, or `cyber_access` changes
- compaction rewrites history
- `/shake` drops media
- a rewind reloads the session
- a person sends a prompt

Changing only the effort or service tier does not clear the halt, even when the
choice was queued during the refused turn.

Because `safety_halted` lives in actor state rather than the database, a daemon
restart clears it.

Session deletion coordinates closure with the runtime and durable state.
[`session_deletion.gleam`](../apps/albedo/src/albedo/session/registry/session_deletion.gleam)
owns the daemon deletion path. Agent code cannot invoke deletion through
`agents.delete`. See [agents](agent-sessions.md).

## Generated titles

[`session_naming.gleam`](../apps/albedo/src/albedo/session/turns/session_naming.gleam)
owns title inference and naming intent inside the session actor. The first
accepted human message of an unnamed root session starts one tool-free request
alongside the answer. It uses the session's profile and model, or the fallback
profile and its model for a session an
[agent runs](acp-client.md#requests-outside-a-turn), asks for effort `none` (so
the provider sends the lowest level the model accepts), bounded output, and a
30-second deadline. Failed initial requests are not retried, so the
latest-message fallback remains until someone names the session.

`/retitle` uses `POST /sessions/{id}/title-generation` with `{}` and no required
`If-Match`. Admission does not change the configuration revision. A successful
regeneration sets the person's name, whereas failure leaves it unchanged and
emits a notice without failing the main turn. Context is bounded original human
text and visible assistant replies, not expanded skills, pastes, attachments,
ACP resource links, system context, or tool output.

One title worker runs per session through
[`session_run.supervised`](../apps/albedo/src/albedo/session/work/session_run.gleam).
Newer naming intent, including no-op names and model or profile switches,
supersedes pending results.

The title generation state is actor-local. `auto_title_attempted` is set to `2`
when the first accepted human message claims an initial attempt, and to `1` when
that attempt settles or a user stop cancels it. A first human message that
starts no attempt, because the session is already named or a title job is
running, sets `auto_title_attempted` to `1` at once, while a message with no
text claims nothing. On reload, `resume_initial` retries only sessions left at
`2`, never forks, rewound archives, or settled attempts. Closing the session
cancels its title worker, and Stop cancels an initial title only within the
captured input boundary. See [commands](commands.md).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Durable operation admission](operations.md)
- [Inbox](inbox.md)
- [ACP adapter](acp.md)
- [ACP client](acp-client.md)
- [Plugins](plugins.md)
