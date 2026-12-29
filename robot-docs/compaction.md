# Compaction

Compaction changes the conversation projected into a model request. The durable
transcript remains the source for text history, but tool-output image payloads
can be elided. The strategy interface and request preparation live in
[`compaction.gleam`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam).
The [context inspector](context.md) reports the prepared request and its
compaction observation.

Explicit HTTP compactions use
[durable receipts](operations.md#compaction-receipts). Connection loss does not
cancel accepted work. The [web client](../web/src/lib/api/sessions.ts) follows
the same action while its receipt says `running`, even when a fold takes several
minutes. The receipt preserves a failed result after a strategy was applied, and
interrupted receipts require inspection before new work.

## Request preparation

A `Strategy` supplies `project` and `compact`. Projection reads saved strategy
state without writing it or calling a model.
[`prepare`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) projects the
history, applies notes layers, and compacts when the strategy says the
projection is due or the request forces compaction. It compacts at most once per
request, then projects again. Errors propagate unless the caller opts into
[automatic fold recovery](#summary-failures-and-progress). Because a due request
projects twice, keep work that only the compaction needs, such as rendering or a
full measurement, out of `project`.

The daemon calls `prepare` from
[`context/preparation`](../apps/albedo/src/albedo/agent/context/preparation.gleam),
which takes a `Preparation` record from whoever drives the turn: the model loop
fills it with its summarizer, sizing, and cache answer.
[`context/provider_request`](../apps/albedo/src/albedo/agent/context/provider_request.gleam)
builds the provider request from the prepared history.

A session whose turns an external agent runs has no request of Albedo's to
prepare, and its history lives in the agent's conversation. Its turns and
`/compact` call the same `prepare` through
[`agent_handoff`](../apps/albedo/src/albedo/session/routing/agent_handoff.gleam),
with the agent as the summarizer and the agent's own report as the request's
size. A saved fold ends in a new agent conversation that starts from it. See
[ACP client compaction](acp-client.md#compaction).

A strategy's capacity comes from
[`effective_window`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam).
The session's own window comes first, then the strategy's configured
`contextWindowTokens`, then the model catalog's window. With none of these, only
a forced compaction runs, against an estimate of the request. Do not reorder
these sources in a strategy, and read strategy settings when the strategy runs
rather than when the extension is declared.

A `View` reports `folds`, the number of leading request inputs that stand for
stored folds. Those inputs change only when the strategy compacts, so a layer
inserts what it adds after them and the provider's prompt cache stays valid up
to that point. Report the real count. A `0` puts notes ahead of the folds and
breaks the cached prefix on every notes change.

A strategy may report a `horizon`: a user row's seq such that, until a forced
compaction, `project` and `compact` read nothing of the history before it.
`coding-lcm` and `persistent-agent` report the newest user row their frontier
folded, through
[`albedo_lcm.horizon`](../packages/albedo_lcm/src/albedo_lcm.gleam); the others
report none. Notes layers read the whole history, so a strategy under any reads
it all. A turn hands such a strategy only the rows from the horizon on and the
newest input before them, and adds the inputs it left out to the observation's
`before_items`. Before a forced compaction, which may size the whole history, it
reads them in.

The first turn under a horizon reads the whole transcript once and keeps only
its [prefix](../apps/albedo/src/albedo/agent/model_loop/history_prefix.gleam):
how many inputs the rows before the cut project to, their newest entry, and the
ids of their python calls. That turn already goes on without those rows, so its
steps cost nothing for them, and the session holds the prefix for the turns
after it. Later turns under the same cut, profile, protocol and renames read
only the rows from the cut on
([`session_history.opening`](../apps/albedo/src/albedo/session/history/session_history.gleam))
and only count the rest, as long as no stored row before the cut changed since
and no image fit is stored after it. After a fold moves the horizon to a later
user row, the next turn reads from the earlier cut on instead of the whole
transcript: the rows from the earlier cut on must read as they did for the turn
that held the prefix, and the rows from the new cut on must read alone as they
do within them. It adds the rows before the new cut to the held prefix and holds
the grown prefix under the new cut. When the held prefix no longer describes the
rows before its cut (a rename, another profile or protocol, a changed row), when
an image fit is stored from that cut on, or when a result among the rows read
answers a call before them, it reads the whole transcript, as a session holding
no prefix does. Triggers in
[the transcript tracking script](../apps/albedo/src/albedo/records/history/conversation/sql/install_transcript_tracking.sql)
log every change to a stored row other than an append in `transcript_rewrites`,
so a write that rewrites, moves, deletes or reinserts a row needs no step of its
own to retire a prefix. A
[session move](../apps/albedo/src/albedo/records/transfer/transfer.gleam) leaves
the rewrite log on the source daemon. The destination builds its own prefix from
the transferred transcript.

The loop reads the whole history in when a tool result in the tail reads as a
cell's only because of a python call before the cut, when the request's shared
end with the history reaches the newest prefix input, or when a compaction is
forced. Keep the cut at a user row: a projection merges nothing across one.

The [model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) shares
one whole read per window across usage restoration, token counts, summaries and
requests. The turn process keeps only the rows before the cut or the read error.
Each caller supplies its current tail, including any new tool results. The
process drops the cached result when the turn ends. Counts that outlive a
request, such as the replaced inputs in its prefix identity, include what the
window left out
([`provider_request.Extent`](../apps/albedo/src/albedo/agent/context/provider_request.gleam)).

When a tool result refuses the prefix, the warning names the session, the cut,
the result's row and its index from the newest end of the tail.

Keep the lazy image readers in the
[turn loader](../apps/albedo/src/albedo/records/history/conversation_transcript.gleam)
and [`fold_sources`](../packages/albedo_sdk/src/albedo_sdk/history.gleam)
identical for the same store. Input equality includes the reader closure, so a
different reader breaks the shared suffix at the image.

[`triggered`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) triggers a
forced compaction regardless of capacity. Otherwise it compares the request's
size with a percentage of known capacity. Without capacity it does not trigger
automatically.

Every strategy sizes through `Context.sizing` (`compaction.Sizing`) rather than
turning lengths into tokens itself. A request's size comes from the first
available source:

1. the provider's count endpoint when its route has one (`Upstream.count`)
2. the reported input and output tokens of the request it continues, plus an
   estimate of what came after
3. an estimate of the whole request

[`measured`](../apps/albedo/src/albedo/agent/model_loop/measured.gleam) owns
that continuation rule. It tracks what a reply's usage measured (how many inputs
its request carried and their input chain, or nothing when the reply reported no
usage). A new request continues that measurement only while it starts with the
same inputs. [The loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam)
keeps the value between steps and rebuilds it from the request ledger after a
restart. Restoration projects the saved state once. It uses that projection both
to check what the provider saw and to identify the inputs its usage covered.
Preparing the live request still runs separately, with sizing and compaction
enabled.

A new build can word a stored fold or the system prompt differently, so the
restored request no longer hashes to the one the provider measured. Restoration
keeps the measurement when the request still carries the same rows: the same
strategy replaced as many of them, and the measured request's reply follows
exactly the inputs it carried. A changed prompt is counted again whole on top of
the measurement. The estimate of the whole request is used instead when it is
smaller, because the rows have shrunk since, or when the rows are not the same.

For a trigger, use
[`compaction.projected_size`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam)
with the strategy's inputs and number of leading folds. `Notes.read` loads saved
notes once for that projection. Its pure transform must insert the same inputs
with or without an observation: the strategy sizes them before it has an
observation, then the SDK applies the transform to the outgoing view. This keeps
unchanged notes in the measured prefix. Changed or missing notes still break a
match. Use `sizing.request` directly for auxiliary requests without notes.

After an ordinary or planned fold, the SDK measures the final request again only
if the notes layers changed its inputs. This updates the observation, not the
trigger decision. Keep the request size out of `Observation.source`.
`describe_source` renders it from the latest total, including any provider usage
that replaces an estimate.

Rows are priced by their source session and sequence from the reported usage of
the calls that wrote and first sent them (`requests.row_costs`). Inputs without
a known source use estimates, including synthesized inputs with the same content
as a transcript row and one-to-many provider projections. The
[link lookup](../apps/albedo/src/albedo/records/storage/requests/sql/linked_rows.sql)
reads the requested rows once and then finds the other transcript rows that
share their provider requests.

[`size`](../packages/albedo_model/src/albedo_model/size.gleam) is the only
module that estimates token counts. It computes a crude length measure, pricing
clips by their route (`size.Route.clips`, see [media](media.md)), and multiplies
by a correction factor taught by each response for its route and model. That
correction stays priced high until a route has reported three times and is held
within one to four times the crude measure. Each observation's `size` reports
how much of the total was counted, reported, or estimated, along with the
correction factor used (see [the context inspector](context.md)).

Each strategy's observation names where it compacts as `trigger_tokens`, in the
same measure as the observation size's `tokens`. For `rolling`, `snapcompact`,
and `coding-lcm`, `trigger_tokens` is their share of the window rounded up to a
whole token, which is the boundary
[`triggered`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) compares
against. For `persistent-agent`, it is `foldTokens`, or 85% of a smaller window.
Both the full and summary context views carry `trigger_tokens`, which stays null
until a request is observed. The context meter draws compaction at that point
and counts the tokens remaining until it, and draws neither when the strategy
reports none. Clients must not derive the point from the window themselves.

`persistent-agent` and `coding-lcm` size their tails, chunk checks, pressure
relief, and merge guards the same way. `persistent-agent` starts a fold only on
the trusted part of a request's size, meaning provider-measured tokens plus
estimates whose correction factor has settled from reported usage. A request
sized only by a provisional estimate, such as the first after an upgrade, never
folds, and its observation states that fact.

A request that still overflows comes back as a `ContextTooLong` refusal, and
[`loop`](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) forces one
compaction and resends it. That refusal covers a body past the provider's byte
limit as well as a prompt past the context window. Because a session with
screenshots can reach byte or token limits long before its context window, these
provider errors all map to `ContextTooLong`:

- Google's `The message size (N bytes) exceeds 30.000MB limit.`
- Gemini's
  `The input token count exceeds the maximum number of tokens allowed N.`
- [OpenAI-compatible HTTP and stream errors](../packages/albedo_model/src/albedo_model/refusal.gleam)
  that say the prompt does not fit and give the prompt and context token counts,
  even without an error code
- Anthropic's `request_too_large`
- Anthropic's 400 `invalid_request_error` (`prompt is too long: ...`)
- a 413 from any other provider, or from another Albedo's
  [proxy](../extensions/proxy/README.md)

The turn compacts and sends again once. If that is refused too, or there was
nothing to compact, it ends with the refusal and names `/shake`, which drops
media the kept tail still holds.

That forced compaction never replays the refused request to summarize it, since
the summary request would be refused the same way.

## Row sizing in extensions

Use `context.sizing.rows(rows)` when each `compaction.Row` carries the origin of
the occurrence it represents. Use
`compaction.size_inputs(context.sizing, inputs)` for bare inputs, including
summaries and notes created by the strategy. `compaction.size_inputs` replaces
`context.sizing.inputs(inputs)`.

A stored-fold provider returns `compaction.Prior(folds, rest, rest_offset)`. Set
`rest_offset` to `Some(list.length(evicted))` if the provider removes `evicted`
and returns the untouched suffix. Use `None` if the provider rewrites or
reorders that history. Use `compaction.no_prior(history)` when it applies no
folds. A strategy can get that suffix's sourced rows from
`compaction.prior_rows(context.sizing, prior)`.

The `compaction.Project` callback receives `transcript.SourcedEntry` values and
returns `compaction.Row` values. Preserve a source when one projected input
represents the source occurrence. Give a merged or split input `None` for its
source when one occurrence cannot price it.

## Strategies

The `/compact` command retains the active strategy or switches to `snapcompact`,
`rolling`, `coding-lcm`, or `persistent-agent` on an idle session while keeping
the durable transcript intact ([commands](../extensions/commands/README.md)).

- [`snapcompact`](../extensions/snapcompact/README.md) compacts older history as
  rendered image frames or serialized text with a verbatim tail. It inspects the
  request's `ImageLimits` (`VisionProfile`, forced to no images by
  `runtime.upstream` for text-only models) and delegates text-only fallbacks to
  `rolling`'s strategy and storage handle. Its companion `snapcompact-memory`
  owns the archive tables, `transcript.grep` and `transcript.read`, cleanup, and
  rewind following. Its cleanup and rewind following skip a store that has no
  archive table yet.
- [`rolling`](../extensions/rolling/README.md)
  ([`albedo_rolling`](../packages/albedo_rolling/README.md)) maintains an
  incremental summary and clears stale state on transcript rewind.
- [`coding-lcm`](../extensions/lcm/README.md)
  ([`albedo_lcm`](../packages/albedo_lcm/README.md)) maintains a hierarchical
  DAG summary graph owned by `lcm-memory`. `FollowPlugin` handles forks and
  rewinds across strategy switches, and `uncovered_of` preserves the prefix
  tail.
- [`persistent-agent`](../extensions/persistent_agent/README.md) forms dated
  first-person memories and consolidates older levels over the shared LCM graph
  when total memory exceeds `memoryTokens`, recording 24-hour failed-merge
  backoffs locally.

`rolling` and `snapcompact`
[split the tail](../packages/albedo_rolling/src/albedo_rolling/tail.gleam)
between user turns whenever possible. If no whole turn can leave and the tail
exceeds its budget, they can fold through a completed group of tool results.
They keep at least the newest response with all its calls and results, even when
that step alone exceeds the budget. They also show the original task before the
remaining steps if the user row alone fit the budget at fold time.

A whole-turn cut still counts and fingerprints user messages. A cut inside a
turn also counts tool results and fingerprints their IDs in order. Both survive
provider switches that split or merge assistant rows. The tagged fingerprint
records whether to show the task, so a new estimate does not change the cached
prefix. Neither strategy moves the history horizon inside a turn.

See [shared library tables](extensions.md#shared-library-tables) for how
strategies share `rolling` and `lcm-memory` storage handles.

## Persona compaction instructions

A [prompt value](prompts.md) can carry a `compaction` policy separately from its
main instructions. A [persona library entry](../extensions/personas/README.md)
is one source of this value. `augment` adds the policy's instructions to the
strategy's task. `replace_system` uses them as the summarizer's complete system
prompt and sends the strategy's task in a separate input. The session pins the
resolved policy. Source-file or catalog edits do not change it. An explicit
prompt change affects later compactions, not saved summaries. A compaction-only
value leaves main instruction loading unchanged.

The policy applies to history summaries and summary merges. `persistent-agent`
also applies it to a memory formed in band, at the end of a turn's own request:
`augment` appends the policy's instructions to the memory note, and
`replace_system` skips the in-band memory because that request carries the
session's system prompt, so the fold writes the memory from rows instead. An
in-band memory's output limit never exceeds the limit the turn was sent with,
and it clears the turn's `output_room` so the room is resolved for its longer
prompt. The model loop resolves each attempt's output limit and room once
(`extension.as_sent_sized` for turns using the counted or reported-plus-delta
prompt total, `extension.as_sent` for standalone calls) before it streams,
reserving `request_reserve` plus 5% of any unmeasured estimated tokens so
byte-estimate drift does not push a request over the window. The request
streamed is the one reported as sent and the one whose limit and room its
request row records, and a restored call reads both from that row rather than
resolving them again. Notes rewriting and abandoned-branch summaries keep their
own instructions. Snapcompact's frame archive does not call a summarizer, so the
policy affects only its text fallback.

A system replacement uses a standalone request. It does not replay the main
conversation's cached prompt, so it can cost more than a cached compaction. The
strategy still selects the source history, sets output limits, checks replies,
and commits saved state. A custom prompt does not grant tool execution.

[`SummaryRequest.purpose`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam)
keeps these jobs separate.
[`model_loop.summarize`](../apps/albedo/src/albedo/agent/model_loop/loop.gleam)
applies the pinned policy. Strategies retain ownership of their task
instructions.

## Summary failures and progress

If an automatic fold fails in `compact` or `advance`, the
[model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) checks for
cancellation before reprojecting. If the turn is still live, it reports the
reason in a compaction note and continues. The SDK reads the saved projection
again because the strategy may have saved part of its work. It reports
`fold_failed` without claiming a successful compaction. Projection failures and
errors applying notes still stop the turn.

Within that turn, the next automatic attempt waits for the request to grow by an
eighth or 1024 tokens, whichever is larger. Each further failure doubles the
required growth, up to eight times that amount. The loop and
[ACP agent](acp-client.md#compaction) use the same
[retry rule](../apps/albedo/src/albedo/agent/context/backoff.gleam). A manual
fold or the one retry after `ContextTooLong` never waits and still reports an
error if the fold fails.

[Rolling](../packages/albedo_rolling/src/albedo_rolling.gleam) asks for at most
10% of the window in writing (128 to 2048 tokens). Like LCM, it allows 16,000
tokens for thinking and writing together. The
[provider attempt](../apps/albedo/src/albedo/agent/model_loop/loop/provider_attempt.gleam)
also caps a summary at the model's resolved output limit.

[`reply_text`](../packages/albedo_sdk/src/albedo_sdk/compaction.gleam) rejects
an empty summarizer reply and detects replies that stopped before finishing. A
long reply cut at its output limit is kept as a `Summary` with `cut_off` set,
and its text ends with a closing note for the reader. Code decides on the flag,
never on the note. A summary combined from parts is `cut_off` when any part was,
even when the reply that combined them finished.

`persistent-agent` discards a consolidation merge marked `cut_off` because the
merge lost its end and would replace complete memories. LCM graph nodes and
pending memories store the flag in a `cut_off` column, and a forced
`persistent-agent` fold re-forms any cut-off leaf from its rows. Nodes written
before that column were marked once when it was added by checking whether their
text ends with the note.

A `Summary` also names the provider request whose reply is its text in
`written_by`. That field points to the `provider_requests` row recorded by the
loop for the call, or for the call that joined a summary's parts. Text kept
verbatim has no `written_by` link. Graph nodes and pending memories store the ID
in a `written_by` column so a memory's writing cost can be read from that call's
reported usage rather than from its text. Nodes written before the column stay
unlinked, and nothing guesses a link for them. A transfer shifts the column with
the requests it moves.

Albedo asks [compaction hooks](hooks.md#events) before a fold and after it
commits. Read-only projections do not run hooks. A pre-hook note reaches every
summary, merge, and notes rewrite of that fold, after the instructions of each.
Neither phase can block compaction.

A spawn copies every term a callback captures, including each reference to
shared history. Keep the replay rows and the callbacks for projecting and
measuring the whole request in the fold process.
[`albedo_lcm`](../packages/albedo_lcm/src/albedo_lcm.gleam) passes each helper
its source and a writer. The writer's row pricing and summary callbacks must
also omit the turn history. The
[model loop](../apps/albedo/src/albedo/agent/model_loop/loop.gleam) binds the
summarizer to the provider call, prompt, tools, policy and progress callbacks,
and renders only the supplied rows. This applies to forced folds too.

Compaction exposes progress stages and updates through `ProgressUpdate`.
Consumers must handle failure as well as progress. A compacted request is a
projection, not a replacement for the durable transcript.

A due visual snapcompact request reuses its survey of saved frames and the
verbatim tail. After saving the archive, it builds the outgoing view from the
new archive and remaining rows. See
[`visual_project`](../extensions/snapcompact/src/albedo_ext_snapcompact/extension.gleam).

The [notes layer](../extensions/notes/README.md) rewrites notes when newly
evicted history extends beyond what its saved notes cover. It keeps saved notes
only while the history still starts with the rows they were written from,
checked by the stored row count and a digest of the canonical transcript prefix.
A provider switch or tool-output image elision preserves the digest. Additional
output in the last covered turn preserves the notes and is eligible for
summarization at the next compaction. The digest also binds the notes text and
cut, so notes an older build rewrote are stale after an upgrade. It deletes them
when a rewind truncates the transcript or the session is deleted, skipping a
table that was never created. Notes saved before the digest existed are stale,
so a rewind no follower saw cannot leave notes about replies that are gone.
Summarizer failures keep the prior notes and add a failure observation.
Configuration, storage reads, or saving updated notes can still fail preparation
after the strategy commits.

## Image retention

[`images.elide_evicted`](../apps/albedo/src/albedo/records/storage/images.gleam)
can replace evicted tool-output images with a marker while retaining their text.
Any fit row scaled from an image that no remaining session row shows reverts to
its text note (`fit.note`). Unreferenced payloads, including scaled copies, are
then released. User uploads are excluded from that cleanup. The same module
implements age-based tool-image expiry and runs the payload reads and inserts
that [`sdk/images`](../packages/albedo_sdk/src/albedo_sdk/images.gleam) exposes
([core table operations](extensions.md#core-table-operations)). A transcript row
or a saved summary does not guarantee continued access to an image payload.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Context inspector](context.md)
- [Extensions](extensions.md)
- [Media input](media.md)
- [Python kernel state](kernel-state.md)
- [Plugins](plugins.md)
