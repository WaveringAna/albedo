# Context inspector

The context inspector describes a prepared model request.
[`context_snapshot.from_request`](../apps/albedo/src/albedo/observation/context_snapshot.gleam)
builds sections for present instructions, conversation history, and encoded tool
schemas. The snapshot identifies the provider, model, protocol, and available
compaction observation. See [compaction](compaction.md) for how a strategy
prepares the conversation.

## Request composition

The instructions section contains the request instructions. The history section
represents the prepared inputs, and the tools section uses the provider's tool
encoding. Section metadata includes item and byte counts. History inspection
renders user text, assistant text, and tool output, but replaces images with
metadata and opaque provider replay items with a marker. The inspector does not
expose those payloads. See
[`inspection_entry` and `input_omission`](../apps/albedo/src/albedo/observation/context_snapshot.gleam).

A snapshot can be pending before a request has been prepared. A ready snapshot
has an identity, section previews, and compaction information. Usage metadata
can update the snapshot.
[`session_run.gleam`](../apps/albedo/src/albedo/session/work/session_run.gleam)
captures the prepared request, and
[`session.gleam`](../apps/albedo/src/albedo/session.gleam) reads and can rebuild
the snapshot.

The compaction information carries the request's `size`, a
[`size.Total`](../packages/albedo_model/src/albedo_model/size.gleam) reported by
the strategy, or `null` while the strategy has none. When present, `size` is an
object containing `tokens`, the `measured` part with its source
(`count_endpoint` or `reported_usage`), and the `estimated` part with its
correction. Clients show each part for what it is and label the estimate,
without reconstructing how a count was derived from text.

A ready summary's `media_tokens` gives the tokens used by the request's
pictures, audio, and video by kind, priced on the request's route with
[`size.image_tokens`](../packages/albedo_model/src/albedo_model/size.gleam). The
pricer prices pictures by tiles and clips by how long they play where the wire
publishes a rate (see [media](media.md#formats-and-limits)), before applying any
correction. Only media carried by the request counts, so clips a compaction
summarized or a model does not read are left out.

A client cannot price a clip itself because it does not know how long the clip
plays. The web context meter therefore weighs its images, audio, and video
slices using these numbers, falling back to its own estimate from the history
only for a daemon that omits them.

## Message timestamps

[`transcript.stamp`](../packages/albedo_sdk/src/albedo_sdk/transcript.gleam)
puts the time a user message was accepted on a line before its text:

```text
[2026-12-01T04:43:02Z · Mon Nov 30 2026, 11:43pm UTC-5]
```

The UTC time comes first and orders messages across sessions, machines and
daylight-saving changes. The local time follows so that the model resolves
"tomorrow" against the person's day. It comes from the clock settings of the
daemon's host, with the offset in force at that moment, and is left out while
that offset is zero. A tool result that is not a cell's gets the same line. A
cell's result carries UTC only, as `at` in its JSON header, and so do the rows
the retrieval tools return.

The transcript stores only the UTC time. Each request writes the line again from
it, so changing the host's timezone changes earlier messages and misses the
provider's prompt cache once. Rows written before timestamps were recorded have
no line, which keeps their cached prefixes valid.

## Sessions an agent runs

A session on an [agent profile](acp-client.md#usage-and-context) sends no
request of Albedo's. Its snapshot holds what a new agent conversation would be
handed: the instructions, the python tool, and the history as the compaction
strategy shows it. The compaction `size` is the agent's own report of what its
conversation holds, once it has made one, shown as measured from reported usage.
The agent's conversation itself is not readable from the daemon.

## Selected prompts

A session uses the resolved [prompt value](prompts.md) captured at creation or
its latest explicit prompt change. It does not resolve a catalog ID or read
source paths again. The main instructions compose with the core harness, enabled
extension and tool instructions, and workspace conventions. Assistant display
identity is separate configuration. Neither a prompt source label nor a filename
becomes an identity instruction automatically.

A value with main `system` text replaces the customizable legacy prompt path.
That session does not load `SYSTEM.md` or `APPEND_SYSTEM.md`. A compaction-only
value, an identity-only change, or no prompt override keeps normal legacy
loading and source invalidation. Clearing the main override restores that path.

Snapshots survive restarts, forks, rewind archives, and transfer without a
catalog or source files at the destination. Compaction changes conversation
history, not the pinned main instructions. An idle prompt change rebuilds the
composition and releases the old prompt pin for the next request. Stored legacy
persona snapshots retain their former effective identity instructions and
historical assistant labels.

## Prompt changes in a live session

A reload, or a composition prepared afresh after an unload or a daemon restart,
can change the instructions or context blocks of a session that already sent
them. While the provider may still hold the sent prompt in its cache, the
session pins that prompt and appends a `capabilities changed` note.
[`prompt_changes`](../apps/albedo/src/albedo/agent/context/prompt_changes.gleam)
writes it: every line that the current prompt adds or removes compared with the
sent one, or the whole text when that is shorter. Each note covers every
difference, so the newest is enough after a rewind. The pin is released when one
of these happens:

- Compaction replaces more of the history the prompt was cached with.
- A turn starts after the prompt's cache has run out.
- The tool set or the selected prompt changes.
- The base prompt changes, for example when `SYSTEM.md` is added to the
  workspace, edited or removed. The new base replaces the old one from the next
  turn, because a note beside the old one would only add to it.
  `APPEND_SYSTEM.md` and context blocks stay pinned. Only the joined text is
  saved, so dropping the first extension instruction block can also release the
  pin.

When the cache has already run out, a changed prompt is sent as it is, and the
note only says that it supersedes earlier notes. A running turn keeps the prompt
it started with.

`sessions.prompt_warm_until` holds the time after which no provider can hold the
prompt. Only a lifetime that a request asked for with its cache marks, as Claude
requests do, has such an end. A provider that caches by itself, such as OpenAI,
promises none, so a call to one saves a time that never comes and the pin holds
until compaction. A session with no saved time counts as cached too.

The model loop's
[`keep_warm`](../apps/albedo/src/albedo/agent/model_loop/loop/provider_attempt.gleam)
saves the time before each call that carries the prompt goes out, side questions
and warming pings included, and again when the call ends. A provider may report
usage only when a response ends, so a stopped or crashed call could otherwise
warm the cache unseen. A call whose time cannot be saved is not sent. The time
only moves later while the prompt stays the same, so a switch to a shorter
lifetime does not bring it forward.

The time is the longest lifetime the call asked for plus ten minutes, which
covers the provider's own retries before the call goes out and small clock
differences between hosts that a session moves between. A build from before the
column does not move the time, so running one in between can replace a cached
prompt once.

[`session_prompt.gleam`](../apps/albedo/src/albedo/session/history/session_prompt.gleam)
owns the pin and the notes. It saves the pin, the note and the prompt the model
was told about in one transaction, which looks at the time again before it
releases a pin. If that fails, the sent prompt stays pinned and the change is
announced the next time the session reloads or its composition is prepared.

`session_prompts` holds the pinned prompt and the one the model last knew.
[`stored_prompt`](../apps/albedo/src/albedo/records/storage/stored_prompt.gleam)
compresses their instructions and context. When a frame is smaller, it goes in
`instructions_packed` or `context_packed` and the plain column beside it is
empty. Rows from older builds, including ones a move brings later, hold plain
values and are read as they are. A damaged frame, or a value in both columns, is
a read error and never becomes prompt text. A pinned context that holds anything
shaped like an image hash stays plain, because image cleanup and session moves
search its bytes for the images it names.

## Local API

The session request handler in
[`http_sessions.gleam`](../apps/albedo/src/albedo/http/sessions/http_sessions.gleam)
serves the summary at `/sessions/{id}/context` and sections at
`/sessions/{id}/context/{snapshot_id}/sections/{section_id}?page=0`. A section
request requires its captured snapshot identity and a page. A changed snapshot
returns HTTP 410 with `context_changed`. An unknown section or page returns HTTP
404 with `context_section_unknown`. Request-list pagination parameters are
rejected for these resources.

[`context_snapshot.page`](../apps/albedo/src/albedo/observation/context_snapshot.gleam)
numbers pages from zero and caps each page at 8,000 Unicode scalars. A pending
snapshot cannot provide a page. The terminal inspector consumes this interface
in [`inspector.go`](../cli/internal/tui/screens/inspect/context/inspector.go).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Compaction](compaction.md)
- [Audio and video input](media.md)
- [Provider requests](provider-requests.md)
- [Web client](web.md)
