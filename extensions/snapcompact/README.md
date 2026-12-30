# Snapcompact (`albedo_ext_snapcompact`)

[The snapcompact package](src/albedo_ext_snapcompact.gleam) registers the
`"snapcompact"` compaction strategy and `"snapcompact-memory"` archive reader.

- `"snapcompact"`
  ([`extension.gleam`](src/albedo_ext_snapcompact/extension.gleam), off by
  default) requires `["snapcompact-memory"]`, owns `snapcompact_frames` and
  `snapcompact_archive`, and declares no capabilities (`uses: []`). It registers
  `SettingsPlugin`, `CompactionPlugin`, and a `FeaturePlugin` referencing
  `rolling`'s storage owner for text fallback. Its settings use `triggerPercent`
  (default 80), `tailPercent` (default 10), `archivePercent` (default 20), and
  optional `maxFrames` (capped at 80), enforcing
  `0 < tailPercent < triggerPercent < 100` and `0 < archivePercent < 100`. The
  strategy reads these settings when it runs, so a saved change applies to the
  next request. It takes its window from `compaction.effective_window`, surveys
  history once per request, and reports the number of leading fold inputs as
  `View.folds`.
- `"snapcompact-memory"` (`memory` in `extension.gleam`, on by default) has no
  extension dependencies (`requires: []`), owns `snapcompact_frames` and
  `snapcompact_archive`, and declares no capabilities (`uses: []`). It registers
  schema initialization, `TransferPlugin`, `CleanPlugin`
  (`extension_sql.delete_session`), `FollowPlugin`, `ToolPlugin`
  (`transcript.grep`, `transcript.read` and `transcript.passages`), `FoldPlugin`
  (which exposes saved archive text to other strategies), and
  `FeaturePlugin(rolling.owner())`. `FollowPlugin` clears the session archive on
  `follow.Truncated` in the rewind transaction. Cleanup, rewind following, and
  the fold reader skip a store with no `snapcompact_archive` table yet, because
  both run for every declared extension.

## Storage

[`rows.gleam`](src/albedo_ext_snapcompact/rows.gleam) reads and writes both
tables. A cached frame is its PNG in `snapcompact_frames.png`. Its `hash` stays
the SHA-256 of the base64 text a request carries, and `rows.frame_data` encodes
the PNG again and checks it against that hash when a request reads the image.
Archive text goes through
[`packed`](../../packages/albedo_bytes/src/albedo_bytes/packed.gleam), which
puts longer text in `snapcompact_archive.packed` as one compressed frame. A
filled binary column leaves the text column empty, and a null one means the text
column holds the value. A damaged archive or frame is an error, never different
content.

Two [migrations](src/albedo_ext_snapcompact/migrations/binary.gleam) belong to
`"snapcompact-memory"`. `snapcompact_binary_columns` (additive) adds the
nullable columns. `snapcompact_binary` (breaking) packs the rows still held as
text, 16 to a transaction, so an interrupted run continues at the next startup.
It keeps no completion marker, because it also packs archives a move from an
older daemon imported as text. Text that would not read back exactly stays as it
is.

Session transfer carries `snapcompact_archive` as stored and leaves the frame
cache out. An older source sends no `packed` column, and its text reads
unchanged. An older target refuses the column before anything moves.

## Frames and archive normalization

Snapcompact reads only the request's `ImageLimits` (`VisionProfile`), never
provider or model names, falling back to `rolling` when images are disabled.
Evicted history becomes one text stream through the SDK's shared
[`transcript.archive_format`](../../packages/albedo_sdk/src/albedo_sdk/transcript.gleam);
do not add a local serializer beside it. A provider item's archive line reads
the item through `message_content.assistant_parts`, which is stricter than the
shared `replay_parts`. A shape it refuses, such as `"tool_calls": null`, is kept
as a raw `¶turn:` line, so rows archived before the formats were shared keep
their bytes.
[`archive_bytes_test`](../../packages/albedo_sdk/test/albedo_sdk/protocol/archive_bytes_test.gleam)
holds the old serializer as its oracle. It expands tabs to 4 spaces, collapses
carriage-return and line-feed runs, and strips ANSI CSI and OSC sequences over
Unicode scalars (replacing invalid bytes with replacement characters). It then
renders batches with `sdk/renderer` (`albedo-render`, 30 s timeout) through
[`albedo_ports`](../../packages/albedo_ports/src/albedo_ports.gleam). Session
transfer carries saved archive text so the destination re-renders frames on
demand.

When the archive outgrows its frame budget, the middle drops. The first frame
and the newest ones stay. Messages the person typed in the dropped part move to
frames right after the first, up to a quarter of the budget. The newest go in
first, and one that doesn't fit is skipped. `¶cut:` marks where they end.

The archive is only text, and `generated_openings` is how `bound` tells rows the
harness wrote from typed ones. Add the opening of each new kind of harness row
there, or it is kept as if the person typed it.

See [compaction](../../robot-docs/compaction.md).
