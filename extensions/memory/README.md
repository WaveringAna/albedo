# Memory (`albedo_ext_memory`)

`"memory"` ([`extension.gleam`](src/albedo_ext_memory/extension.gleam), on by
default) stores durable project memory and dated journal files on the daemon
host, reading across linked workspaces while keeping writes scoped to the
current workspace's origin.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `TransferPlugin`, `ToolPlugin` (`memory`), `LinkedSummaryPlugin`,
  `ManagedPlugin`

[`memory.py`](../../python/bindings/session/albedo_plugins/memory.py) exposes
`memory.read`, `save`, `append`, `edit`, `restore`, `journal`, `grep`, and
`search` (FTS5 over paragraphs).
[`files.gleam`](src/albedo_ext_memory/files.gleam) owns file storage and
snapshots.

## Revisions

Each write to `memory.md` keeps the content before and after it under
`memories/.v2/<slug>/revisions/<revision>.md`. A revision is the first 16 hex
characters of the SHA-256 of the full text. `memory.read()` returns the text
with `.revision` (None when `max_chars` truncated it) and `.truncated`;
`memory.save(text, revision=)` refuses a stale revision,
`memory.edit(old, new, revision=)` replaces one unique occurrence in place, and
`memory.restore(rev)` restores a kept revision. A save or edit refuses the
truncation marker, so a capped read can never be written back as the whole file.

## Snapshots, identity, and locks

[`extension.gleam`](src/albedo_ext_memory/extension.gleam) exposes
`export_snapshot(workspace)` and
`import_snapshot(target, origin, transfer_id, snapshot)` for daemon moves.
Export captures `memory.md` (omitted when empty) and `journal/YYYY-MM-DD.md`
(retaining empty journal files) from `$ALBEDO_HOME/memories`. Exports do not
follow workspace links.

`files.gleam` keeps each workspace's directory under `memories/.v2/`, named with
up to 180 ASCII characters of its legacy slug (or `workspace` when empty),
followed by `-` and the first 16 lowercase hex characters of the SHA-256 digest
of the workspace. A legacy slug holds only ASCII letters, digits, and `-`, so no
legacy directory can be `.v2` or sit inside it. Without that prefix, the hashed
directory of `/ws/alpha` would be the legacy directory of a workspace named
`/ws/alpha-<that digest>`. The digest keeps workspaces whose names differ only
in punctuation in separate directories.

The workspace is hashed exactly as the daemon keys it, and
[`location.parse`](../../packages/albedo_sdk/src/albedo_sdk/location.gleam)
keeps a local path verbatim. Memory does not fold `.`, `..`, or separators and
does not resolve symbolic links. Lexical folding could merge distinct
directories: when `/ws/link` points at `/elsewhere/sub`, `/ws/link/../project`
is `/elsewhere/project`, not `/ws/project`. Resolving links would make a
workspace's directory depend on the daemon host's file system, which a remote
session's path does not live on. Two spellings of one directory, such as
`/ws/project/` and `/ws/project`, therefore keep separate memories, as sessions
keep them separate. Do not add normalization here without making the daemon key
workspaces the same way.

While the hashed directory is missing, reads and exports fall back to the legacy
unhashed directory when its slug is nonempty and at most 255 bytes. The legacy
directory may be a link only to another legacy directory directly under
`memories`, one whose name is itself a legacy slug: ASCII letters, digits, and
`-`, nonempty, and at most 255 bytes. A link into `.v2` would let fallback
recovery race writes to a hashed directory under a different lock, and a link
elsewhere, including a directory under `memories` that no slug names, would
adopt files that are not this home's memory, so reads and writes through either
fail. A fallback read also fails when the legacy `journal` or `.transfers` is a
link or not a directory, as adoption does. Through a link to another memory
directory's journal, a read would finish that directory's pending imports under
this directory's lock, racing that directory's own adoption copy.

The first write copies the legacy directory's memory, journal, receipts, and
transfer manifests into a staging directory and renames it to the hashed name.
Adoption copies only the entries memory keeps: `memory.md`, `journal/<date>.md`,
their `.imports` receipts, and `.transfers/<digest>` manifests. Each must be a
regular file, not a link, within its bound: 1 MiB for memory and journal files,
3 MiB for receipts, and 32 bytes for a manifest. `journal` and `.transfers` must
be directories, not links. A recognized entry that breaks these rules refuses
the adoption and the write, and leaves the legacy directory as it was. Anything
else in the legacy directory is left behind, since no memory operation reads it.

Adoption finds files the way reads do, through one list of payload names.
`memory.md` and each `.imports` receipt are looked up by name, not matched in a
directory listing, and copied under that name. On a case-insensitive file
system, a read of `memory.md` finds `MEMORY.MD`, so adoption copies it too, as
`memory.md`. Journal days come from listing `journal`. A day counts when a
listed name is exactly `<date>.md` or `<date>.md.imports`, the rule reads use,
so a day listed only as `<date>.MD` is neither read nor adopted. Manifests come
from listing `.transfers` and are looked up under the lowercase digest that
imports use. Keep reads and adoption on the same lookup. A copy that matched
listed names would drop a file that reads had shown.

The staging directory is created exclusively, after removing stages that an
interrupted adoption of the same workspace left behind. The workspace lock is
held, so none of those stages is in use. Each copied file is synced, then each
staged directory, and `.v2` after the rename. A host crash therefore cannot
leave a hashed directory that hides legacy files it lacks. The hashed directory
holds every legacy entry adoption recognizes, or does not exist. The legacy
directory is left in place, so an older daemon still reads it, but it no longer
receives writes. Do not delete it to force adoption, and do not write to the
hashed directory without going through the write lock.

[`albedo_file.with_lock`](../../packages/albedo_file/src/albedo_file.gleam)
serializes operations on one workspace's hashed directory inside the daemon's VM
(not an OS lock across processes), holding at most one workspace lock at a time.
Two daemons must not share one memory tree. The home claim keeps two daemons off
one `$ALBEDO_HOME`, but nothing stops two homes from sharing `memories` through
a link, and their locks would not see each other. That is unsupported. All read
and write operations (`load`, `linked`, `read`, `documents`, `save`, `append`,
`journal`, `export_snapshot`, and `import_snapshot`) run under `with_lock` and
call `recover_import` before reading or writing a file.

Workspaces whose legacy slugs collide, such as `/ws/a-b` and `/ws/a_b`, share
one legacy directory but not a workspace lock. A read that falls back to the
legacy directory, which may finish a pending import there, and the adoption copy
of a first write therefore also hold a lock on the legacy directory itself.
Otherwise an adoption could copy `memory.md` before another workspace's import
and its receipt after, losing the imported text for good. The workspace lock is
always taken first and the legacy lock second, never the other way round. The
copy reads each legacy file under both locks, since reading outside them would
lose that pairing. The
[contained reader](../../packages/albedo_file/README.md#contained-reads) uses
nonblocking opens, so a FIFO is refused without waiting for a writer.

The legacy lock is keyed by the directory's device and inode, not by its slug.
Different slugs can name one directory: `Foo_Bar` and `foo-bar` on a
case-insensitive file system, or a link to the directory. Those spellings must
wait for the same lock. The identity is read again once the lock is held, and a
directory replaced while the caller waited is refused rather than used under the
old directory's lock.

## Validation, merge, and recovery

Source files and merged targets are capped at 1 MiB, and snapshots at 16 MiB.
Journal filenames must match the date format without calendar validation.
Exports fail on unreadable or oversized files rather than skipping. Imports
validate paths, duplicates, UTF-8 encoding, and snapshot size upfront, and bind
`.transfers/<digest>` manifests. Reusing a transfer identity with changed files
fails. Target adapters skip empty staged lists without creating a manifest.

An empty target receives source bytes verbatim. Nonempty targets keep existing
content and append imported `memory.md` under
`## imported from <workspace> on <utc-date>`, copying missing journal days and
appending shared days.

File imports write a pending `<file>.imports` receipt holding the file's bytes
before and after the import, fsync and rename a temporary file, and commit the
receipt. A receipt is at most 3 MiB, enough for two 1 MiB payloads and their
sources. Reads refuse a larger receipt without loading it, refuse a compressed
term, which the writer never produces, and refuse a pending payload over 1 MiB
or one that is not UTF-8. Recovery therefore never replaces a readable file with
text memory cannot read back. Adoption applies the same checks to each legacy
receipt before copying it, and copies the bytes it checked. A legacy receipt it
refuses also refuses the first write, so no hashed directory appears and the
legacy directory stays as it was. Reads keep falling back to it and report the
same receipt error for that file. Committed receipts guarantee idempotent
retries (reusing the transfer ID never overwrites later `memory.save` edits).
Unreadable receipts or mismatched target bytes during pending recovery fail with
a conflict. `documents` fails with that error too, so `memory.grep()` and
`memory.search()` raise instead of reporting no matches for a file they could
not read. A memory or journal file that is not UTF-8 or is over 1 MiB is still
left out of their answer. Receipts and manifests are never pruned automatically,
so do not delete metadata to force a retry.

`files.gleam` uses
[`albedo_file`](../../packages/albedo_file/src/albedo_file.gleam) and
[`albedo_file/info`](../../packages/albedo_file/src/albedo_file/info.gleam)
directly for reads, appends, directory creation, directory listings (skipping
non-UTF-8 entries via `file:list_dir_all`), atomic replacement, and locking with
zero Erlang FFI, encoding receipts and digests through
[`term_codec.gleam`](../../packages/albedo_bytes/src/albedo_bytes/term_codec.gleam).

See
[`memory_snapshot_test.gleam`](../../apps/albedo/test/albedo/assembly/composition/history/memory_snapshot_test.gleam),
[`files_test.gleam`](test/albedo_ext_memory/files_test.gleam),
[`transfer_owners_test.gleam`](../../apps/albedo/test/albedo/records/transfer/transfer_owners_test.gleam),
and [workspaces](../../robot-docs/workspaces.md).
