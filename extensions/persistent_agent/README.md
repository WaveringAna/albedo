# Persistent agent (`albedo_ext_persistent_agent`)

`"persistent-agent"`
([`extension.gleam`](src/albedo_ext_persistent_agent/extension.gleam), off by
default) forms dated, first-person memories in the background and folds and
consolidates older history over the
[shared LCM summary graph](../../packages/albedo_lcm/README.md) owned by
[`lcm-memory`](../lcm/README.md).

- **Requires**: `["lcm-memory"]`
- **Uses**: `[]`
- **Tables**: `persistent_agent_failed_merge`
- **Plugins**: `SettingsPlugin`, `CompactionPlugin`, `ToolPlugin`,
  `CommandPlugin`, `OwnedManagedPlugin`, `CleanPlugin`, `TransferPlugin`,
  `FeaturePlugin`

## Memory formation and consolidation

Settings (`persistent-agent`) default to `foldTokens = 400_000` (or 85% of a
smaller window), `tailTokens = 100_000`, `memoryTokens = 60_000`,
`chunkTokens = 25_000`, `reformDays = 3`, and optional `contextWindowTokens`.
`OwnedManagedPlugin` runs a background memory former once uncommitted history
passes `chunkTokens`. Folds start only once request sizes rely on trusted
measured usage or settled estimates (never provisional estimates).

The former asks for a memory at the end of the turn's own request, so the
provider reads the prefix from cache. The former releases that request at the
end of the turn, even if the memory failed or the turn was cancelled. A later
turn with no successful call cannot replay it. The next successful turn or fold
can still form a memory from the stored rows.

The former reads the session's compaction policy
([persona compaction instructions](../../robot-docs/compaction.md#persona-compaction-instructions))
when it forms a memory. `augment` appends the policy's instructions to the
request, and `replace_system` skips the in-band memory, leaving it to the fold.
The memory's output limit is the lower of 16,000 tokens and the turn's own
limit. [`reading.gleam`](src/albedo_ext_persistent_agent/reading.gleam) marks a
stretch as reading when tool outputs of 2,000 tokens or more hold at least half
its tokens; such a stretch, in-band or from rows, is asked for as the reader's
own account, so the memory keeps the agent's voice instead of taking on the
document's.

When total memory exceeds `memoryTokens`,
[`consolidation.gleam`](src/albedo_ext_persistent_agent/consolidation.gleam)
plans batches oldest-first with up to four concurrent merges per compaction
pass:

- It merges groups of four at the same level, falling back to pairs.
- It keeps the newest trailing level-0 group intact unless that group spans the
  whole frontier with nothing merged yet.
- Merged parents stay in the LCM graph for `lcm.grep`, `lcm.describe`, and
  `lcm.expand`.

A merge reads one level below the memories it replaces, so no level is a summary
of summaries: a batch of written memories is merged from the transcript rows
they cover, and a batch of consolidated memories from their children in the
graph. A batch of mixed levels, one over another strategy's archive pointer, or
one whose lower level is missing or exceeds one summarizer request
(`lcm.summary_input_tokens`, 200,000 tokens) is merged from its own memories.
When the merge does not see the memories it replaces, it is asked for a word
count derived from their measured size.

[`run_jobs`](src/albedo_ext_persistent_agent/extension.gleam) prepares each
merge or forced rewrite in the fold process as a worker slot opens. The worker
gets its own source, instructions and summary callbacks. Do not capture the
compaction context, the frontier or the measurement function in that call:
spawning a helper would copy the history they hold. A preparation error fails
only that item. The fold still saves the other successful results.

Merges that hit output limits (`cut_off`) or fail to reduce size by at least 10%
are discarded. If a pair merge also fails or is discarded,
[`failures.gleam`](src/albedo_ext_persistent_agent/failures.gleam) records a
24-hour (`86_400_000` ms) backoff in `persistent_agent_failed_merge`.

`CleanPlugin` removes session rows from `persistent_agent_failed_merge` (while
`"lcm-memory"` cleans the summary graph). Transfers move the LCM graph through
`"lcm-memory"` and leave failed-merge records behind.

## What the agent is told

A session enables at most one compaction strategy, so this extension's
`ToolPlugin` note reaches only sessions that use it. The note
([`guide.gleam`](src/albedo_ext_persistent_agent/guide.gleam)) says that
memories grow lossier with each merge, that exact canon and running state belong
in workspace files, and that old details should be checked with `lcm.grep`,
`lcm.expand` or `transcript.grep`. The model-callable `/memory-guide` command
returns the full guide, with this daemon's settings appended. Keep the guide in
step with the mechanics above.

See [compaction](../../robot-docs/compaction.md).
