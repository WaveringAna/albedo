# Storage migrations

Storage upgrades run at daemon startup before sessions open. Core and extension
migrations have separate owners. The
[extension runtime](../apps/albedo/src/albedo/runtime.gleam) exposes `migrate`
for extension data migrations.

## Generate typed queries

Put one query per file in `src/<package_namespace>/<owner>/sql/<function>.sql`
under its owning Gleam project. Each directory becomes a Gleam module under
`src/<package_namespace>/generated/sql/`, with a module path that mirrors the
owner path and ends in `_sql`. Use named SQLite parameters and check the
generated parameter and row types against the query, especially for nullable
joins and expressions. Check in the generated modules. An extension keeps its
SQL, generated modules, schema, and migrations inside its own package and
namespace.

Run the [generator](../test/checks/marmot.py) from the repository root. It
selects the [pinned Marmot package](../tools/marmot/gleam.toml) for the current
checkout:

| Change                       | Command                                                         |
| ---------------------------- | --------------------------------------------------------------- |
| Edit queries in one package  | `nix develop -c python3 test/checks/marmot.py extensions/mail`  |
| Regenerate the workspace     | `nix develop -c python3 test/checks/marmot.py`                  |
| Change the production schema | `nix develop -c python3 test/checks/marmot.py --refresh-schema` |
| Check for drift              | `nix develop -c python3 test/checks/marmot.py --check`          |

Normal generation uses the [schema snapshot](../tools/marmot/schema.sql), so it
can rebuild missing bindings before the daemon compiles. For a historical
fixture, pass `--schema PATH` to read an existing migrated database.

Refresh and check runs use
[production storage setup](../apps/albedo/test/albedo/manual/marmot_schema.gleam)
to apply core, kernel, and extension migrations. The private bootstrap VM
supplies current owner-local SQL for fixed script and column-addition bindings,
with includes expanded. Marmot's `bootstrap-manifest` command reads those
sources and writes the JSON manifest of scripts and column batches, and at
startup the existing guard applies each batch on its migration's connection.
Refresh infers query types against that database and validates the whole
workspace before publishing bindings and the snapshot. Use refresh or
`--schema PATH` when the snapshot is missing.

The [commit gate](../test/quick.sh) checks schema and binding drift first. When
those checks pass, the same bootstrap VM seeds sessions and exercises each
registered transfer filter through the production exporter. Schema refresh ends
the VM after schema capture and skips that probe.

If a schema change needs a new migration function, generate its binding and wire
it into startup before refreshing, because refresh compiles the daemon before
running startup. A source-only edit to an existing fixed script or column batch
can refresh that schema and its dependent query bindings together.

### Result types and execution

The [emitter patch](../tools/marmot/albedo-output.patch) uses Marmot's inferred
parameters and row decoders. A query with several columns or a named
`-- returns: Row` returns `Result(List(Row), String)`. An unannotated query with
one column returns a list of the inferred field type. Use a named return for a
stable record contract. Statements without rows return `Result(Nil, String)`.
The [SQLite runtime](../packages/albedo_sqlite/src/albedo_sqlite.gleam) executes
the query and reports SQLite's error message.

Pass the store's connection to generated functions, or pass the generated
function as a callback to the existing store API. Keep the transaction,
snapshot, and migration order that the operation requires.

Albedo supplies the query runtime, so omit `tools.marmot.query_function` from
package configuration.

When SQLite prepares a statement but Marmot cannot infer its types, add explicit
types in leading SQL comments. Use
`-- albedo: columns busy:INTEGER, log:INTEGER, checkpointed:INTEGER` to name and
type every result column in SQLite's order. Use
`-- albedo: binds payload:BLOB?, sender:TEXT?` to override only the named binds
that need it, with a trailing `?` to accept `NULL`. Marmot checks projection
width and retains its inferred bind order.

### Schema scripts and historical layouts

For a fixed schema or connection script, start the SQL file with
`-- albedo: script`. The generated function takes the caller's connection,
executes the script as written, and returns `Result(Nil, String)`. Scripts
accept no bind parameters and must contain at least one statement, and
generation rejects unrecognized Albedo directives.

During generation and drift checks, the workspace driver uses SQLite to split
and prepare each statement with `EXPLAIN` on a disposable in-memory copy of the
current schema or the owner's overlay. Preparing with `EXPLAIN` catches SQLite
prepare-time syntax errors as well as unknown functions and columns in
historical and lifecycle scripts. Use a historical schema overlay when the
script needs a retired layout.

When a preceding migration step supplies a table, put
`-- albedo: requires table temp.example` immediately before the statement that
needs it. That directive permits only SQLite's missing-table error for that
name. Validation permits already-present objects such as indexes, because an
existing index can make SQLite skip the body of `CREATE INDEX IF NOT EXISTS`
while fresh storage bootstrap exercises initializers before those indexes exist.

Each script starts from a fresh copy of its schema. The driver applies ordinary
table DDL to the disposable copy so later statements can resolve staging tables,
and prepares data changes and `CREATE TABLE AS SELECT` without running them.
Verify historical dependencies and effects in migration tests. Follow the
[database access rule](contributing.md#use-marmot-for-database-access) when
migrating runtime-selected tables or operations that depend on SQLite error
codes.

For a batch of conditional column additions, put `-- albedo: add-columns` on the
first line and write one semicolon-terminated `ALTER TABLE ... ADD COLUMN ...`
per line for the same table. That directive also covers a single conditional
addition. Generation checks the statements in order on a disposable SQLite table
with one row, the batch's columns absent, and the other columns available,
skipping evaluation of data-dependent `CHECK` constraints on the synthetic row.
That check leaves the schema snapshot alone.

The generated function takes the caller's connection and returns
`Result(List(String), String)` with the newly added column names in statement
order. At runtime, the shared
[schema guard](../packages/albedo_sqlite/src/albedo_sqlite/schema.gleam) reads
the table once with `PRAGMA table_xinfo` and skips existing columns, including
generated columns, under SQLite's ASCII case rules. Keep the batch and dependent
backfills in the caller's transaction.

If a query uses a retired table or column, put the minimal historical DDL in
`schema.overlay.sql` beside its owner's `sql/` directory. Generation applies the
overlay to a private copy of the schema, including during drift checks. Choose
the historical binding only after inspecting the live schema. Keep overlays out
of the schema snapshot and runtime migrations.

### Shared and dynamic SQL

To reuse literal SQL within an owner, put it in a `name.sql.inc` file in the
same `sql/` directory as its callers. Put `-- albedo: include name.sql.inc` on
its own line where the text belongs. Generation expands includes before SQLite
prepares the query, so bind order comes from the expanded SQL. Include files
contain SQL text without generator directives or further includes.

Put SQL fragments in owner-local files starting with `-- albedo: fragment`. A
filtered row query can use one `/* albedo: predicates */` slot before its fixed
binds. Use named or anonymous fixed binds after the slot, because explicit
`?NNN` binds can collide with inserted predicates. Supply only the required
generated fragments, in binding order, to retain indexable predicates.

For a runtime table name, put a representative table between
`/* albedo: identifier */` and `/* albedo: end identifier */`. Marmot prepares
the representative query, and the generated function accepts a
[validated SQLite identifier](../packages/albedo_sqlite/src/albedo_sqlite/identifier.gleam).
For schema metadata, use direct `PRAGMA` reads because tables can shadow the
table-valued forms even in the temporary schema. In a direct `PRAGMA` identifier
slot, the generated function quotes the supplied name as a SQLite identifier,
including any embedded double quotes. Use a representative object to check the
result shape during generation, supplying that object in the package's scratch
schema overlay if needed.

For transfer SQL that needs several pieces of SQL text, put
`-- albedo: slots name, condition` immediately after `-- albedo: fragment` and
use `{{name}}` and `{{condition}}` in the body. Marmot checks that the declared
names match the placeholders and generates a labelled builder. Pass names and
values through the transfer codec's identifier and binding paths before
composing the statement. Transfer row streaming still steps a prepared statement
on the caller's connection through the
[SQLite driver binding](../packages/albedo_sqlite/src/albedo_sqlite/statement.gleam).

Use `-- albedo: write-template` for a write whose SQL structure depends on the
installed schema. Before the `-- albedo: slots` line, give each slot an example
with `-- albedo: example name: SQL`. Marmot analyzes the example statement and
generates a write with labelled slot arguments and typed SQLite bindings. Supply
slot text only from generated fragments and allowlisted schema identifiers. Keep
values in the fixed bind arguments, outside the slots.

Use `-- albedo: native errors` as the first line when the caller branches on a
SQLite code. That directive emits a `sqlight.Error` result. Put the script
marker on the next line for a native-error script. Other generated operations
return the SQLite error message. The emitter uses `albedo_sqlite.run_native` for
a parameterized statement with no returned rows when the native error contract
is requested, and the string-error effect path uses the same implementation.

Albedo runs generated schema scripts through its own migration phases. Marmot's
standalone migration runner opens a separate connection and records successful
files in `schema_migrations`. Albedo checks known breaking names and takes
backups before it opens the store, so keep migration declarations and execution
with the owning core, kernel, or extension migration.

## Startup order

[server.main](../apps/albedo/src/albedo/lifecycle/server.gleam) checks the
home's [breaking-migration record](#downgrades) before anything opens storage.
Then `server.start` calls `registry.prepare_storage` before serving sessions.
[Core migrations.run](../apps/albedo/src/albedo/records/storage/migrations.gleam)
runs these core upgrades in order, each declared with its compatibility (see
[Downgrades](#downgrades)):

1. image storage
2. transcript classification
3. transcript row kinds
4. session profiles
5. prompts
6. prompt context blocks
7. [prompt frames](../apps/albedo/src/albedo/records/storage/migrations/session_prompt_frames.gleam),
   which compress instructions and context when smaller, keeping pinned contexts
   that may name images readable by SQL
8. titles
9. usage-hour
10. waiting-input, which moves inputs from the retired `pending_inputs` table
    into the [inbox](inbox.md)
11. effort-name, where
    [`effort_names`](../apps/albedo/src/albedo/records/storage/migrations/effort_names.gleam)
    renames sessions' saved `extra-low` effort to `minimal` (the name
    [`types.Effort`](../packages/albedo_model/src/albedo_model.gleam) gives
    Antigravity's lowest tier)
12. transcript text, which creates the
    [text index](agent-sessions.md#messages-and-resources) with every row
    waiting for it
13. [transcript compression](../apps/albedo/src/albedo/records/storage/transcript/transcript_payloads.gleam),
    which packs eligible rows and shares identical frames from old forks. Each
    compression batch suspends the rewrite, text-index and cell detachment
    triggers and restores them in the same transaction. The logical rows have
    not changed.
14. stats-hour, which installs the triggers that keep the
    [hourly activity counts](stats.md) and marks the existing rows as waiting. A
    background drainer counts them after startup in short transactions that
    record how far they got (see [backfill](stats.md#backfill)), so a long
    history does not hold startup

Each migration result is checked, so an error stops the sequence.
[Account migration](../packages/albedo_sdk/src/albedo_sdk/account_migration.gleam)
renames a profile's effort at each startup. Startup prints
`migration <name>: <rows> rows` for each core, kernel, and extension migration
that rewrote rows.

After the core upgrades, `prepare_storage` runs the kernel's
[`cell_images`](../apps/albedo/src/albedo/kernel/migrations/cell_images.gleam)
upgrade and then
[`cell_packing`](../apps/albedo/src/albedo/kernel/migrations/cell_packing.gleam),
which packs sources and links [matching outputs](kernel.md#core-modules).
Installed extensions' data migrations follow. `session_titles`, `effort_names`,
`session_prompt_frames`, `cell_images` and `cell_packing` record their
completion in the `migrations` table so homes that already ran them skip them on
later startups. Keep that name if a migration moves again. The
[runtime](kernel.md#ownership), not an extension, creates the kernel's schema.

[Paperclips extension](../extensions/paperclips/src/albedo_ext_paperclips/extension.gleam)
contributes schema migrations alongside its table initializer. Extension-owned
schema changes belong with their owner. See [extensions](extensions.md) and
[paperclips](../extensions/paperclips/README.md).

## Compatibility and interruption

These core upgrades preserve compatibility across interrupted runs and format
transitions:

- [`session_prompts.run`](../apps/albedo/src/albedo/records/storage/migrations/session_prompts.gleam)
  moves older session prompt columns into the prompt table. Each 16-session page
  copies eligible prompts and clears the populated legacy columns in one
  transaction. A single guarded update clears each affected session row,
  including homes with only some of the legacy columns, and the migration drops
  those columns after all pages commit.
- [`session_context_blocks.run`](../apps/albedo/src/albedo/records/storage/migrations/session_context_blocks.gleam)
  rewrites saved prompt contexts from rendered inputs to JSON name and body
  blocks.
- [`transcript_classes.run`](../apps/albedo/src/albedo/records/storage/migrations/transcript_classes.gleam)
  handles older transcript rows.
- [`transcript_kinds.run`](../apps/albedo/src/albedo/records/storage/migrations/transcript_kinds.gleam)
  records what each older user row is in `transcript.row_kind`. It is the only
  place that reads the frames earlier daemons wrote for notes, notices, letters,
  and skill activations. Readers check the row's kind and never match the text,
  while writers of user rows name their kind.

Inspect each migration's transaction and marker logic before changing its
restart behavior, because these upgrades do not all share one transaction.

## Downgrades

A daemon refuses to start on a home that a newer build upgraded with a breaking
migration this build does not know. Additive changes never block a rollback.

Every migration declares a
[`migration.Compatibility`](../packages/albedo_sdk/src/albedo_sdk/migration.gleam):

- **`Additive`.** A build without the migration still reads the home correctly.
  A new table or index, a nullable or defaulted column, or a backfill of one of
  those is additive. Nothing is recorded.
- **`Breaking`.** A build without the migration would misread or lose data. Rows
  moved to another table, a column renamed, dropped, or given a new meaning, and
  values rewritten into a new format are breaking.

### Record

`migration.apply` and `migration.record` write a breaking migration's name to
the `breaking_migrations` table before the migration writes anything. The table
is created on first use. A data migration's record commits in its own
transaction first, so a run interrupted halfway is still recorded. An extension
schema migration's record commits in the same transaction as its schema change.
Breaking migrations run at every startup and record themselves each time, so the
insert is idempotent.

Transfers do not carry `breaking_migrations`. Each daemon records its own
upgrades.

### Refusal

`server.main` calls `registry.check_storage` after it takes the home lock and
before `server.start` opens storage. It compares the record against
`registry.known_migrations`, which holds every core and kernel migration name,
every migration that the build's declared extensions contain (including
quarantined ones), and the `retired` names. A missing `albedo.sqlite` is a new
home.

The check writes none of the database's files. A read-write connection would
checkpoint a crashed daemon's write-ahead log into the database and delete it on
close, and plain `mode=ro` creates missing sidecars or rebuilds the `-shm`
index. `migration.unknown` picks its options from the files present:

- **No `-wal`, or an empty one.** Uses `mode=ro&immutable=1`. Everything
  committed is in the main file. Because `immutable=1` ignores a log, it is used
  only when none holds commits. The home lock keeps another daemon from writing
  one.
- **A `-wal` with commits and its `-shm`.** Uses `mode=ro&readonly_shm=1`, as
  left by a stopped or crashed daemon. That mode reads the log's commits and
  changes neither file.
- **A `-wal` with commits but no `-shm`.** Fails the check and stops startup if
  the state persists, because SQLite cannot read the log without writing an
  index and the daemon must not miss a record that only the log holds.
- **A `-wal` that exists but cannot be read.** Fails the same way. Only a `-wal`
  that is absent (`enoent`) counts as missing.

The home lock keeps other daemons out, but not every program. Another program's
last connection can checkpoint and delete the log after the check picks
`readonly_shm=1` and before it opens, causing the open to fail. When the files
then call for other options, the check reads again with those, up to three
times.

SQLite closes by checkpointing, deleting the `-shm` and then the log, so for a
moment a closing connection leaves a log of commits with no index. The check
waits 20 ms and looks again within the same three attempts. Only a log still
unindexed after those attempts is treated as a crash's.

The read is bounded at 30 seconds. A read that takes longer is killed, and the
check fails.

The read closes its connection with
[`albedo_sqlite.close`](workspace-packages.md), which completes before
returning. A read-only connection left open makes SQLite refuse the daemon's own
writes to the same file. The read runs in a process of its own so the bound can
kill it, and the check returns once that process has exited.

The check reads files that a store closed just before it, as
[`migration_test`](../apps/albedo/test/albedo/records/storage/migration/migration_test.gleam)
does. `store.close` returns `Ok(Nil)` once each of its connections is closed.
The last of them moves the log into the database and removes the `-shm` file and
then the `-wal` file. A check that ran between the two removals would find a log
with commits but no index and refuse the home.

[`migration_test`](../apps/albedo/test/albedo/records/storage/migration/migration_test.gleam)
verifies that the three files are byte-identical after the check, both for a
stopped home and for one whose record is only in the log.

When a name is unknown, the daemon prints this line to `daemon.log` and halts
with status 78 through `lifecycle.refuse_storage`:

```text
This home was upgraded by a newer albedo (<names>); update albedo or restore a backup.
```

The CLI reports a daemon that exits during startup with the log written since
launch, so `albedo` shows the line. A failure to read the record stops startup
too.

Current CLI-installed systemd units suppress restarts after this refusal, while
older units that exempt only exit 75 need an update. The macOS LaunchAgent
retries nonzero exits, including 78. Update Albedo or remove a CLI-owned agent
with `albedo daemon uninstall` to stop those retries. For a declaratively owned
service, disable it through its declaration owner. See
[the daemon lifecycle](../docs/daemon-lifecycle.md#macos-agents-installed-by-the-cli).

### Backups

The build that runs a breaking migration takes the backup named in the refusal
message. When the check passes, `registry.check_storage` lists the breaking
migrations this build declares that the home has not recorded. If there are any
and the home already has a record, `migration.back_up` copies the whole database
with `VACUUM INTO` to `backups/albedo-before-breaking-<ms>.sqlite` in the home,
then records those names in the same connection.

That backup runs before the runtime opens storage, so the copy predates every
write those migrations make. Recording the names with the copy ensures the next
startup does not copy the home again, even if a migration's owner fails to
install.

The copy is written as `<name>.partial` and renamed into place only once it is
complete. A failed copy removes its partial file, records nothing, and stops
startup. Because the copy holds secrets such as webhook signing keys, `backups/`
is created with mode 0700 and the copy with mode 0600.

After a successful copy, `check_storage` keeps the newest three finished copies
and deletes older ones, along with any `.partial` file a crash left. Partial
files never count toward the three. A home with no record yet is either a new
home or one from before the record whose first startup backfills it. Neither
kind of home is copied.

The storage report counts these copies as migration backups, along with the
`albedo-before-image-store-<ms>.sqlite` copies from the image-store upgrade.
Both the daemon's report
([storage_report.gleam](../apps/albedo/src/albedo/records/storage/accounting/storage_report.gleam))
and the CLI's offline report and cleanup
([storage.go](../cli/internal/storage/storage.go)) list a finished copy older
than 30 days as an old backup that `albedo storage prune --backups` may remove,
and count newer ones as recent backups. Neither lists `.partial` files, which
startup removes. Keep the two name rules in step when adding a new kind of
backup.

[Session byte accounting](../apps/albedo/src/albedo/records/storage/sessions/session_bytes.gleam)
serves both the daemon and offline reports on their existing SQLite snapshots.
The offline report checks required columns and supports older layouts with
missing tables or pinned context stored on the session row.

To roll back across a breaking migration, stop the daemon, put the copy in place
of `albedo.sqlite`, and remove `albedo.sqlite-wal` and `albedo.sqlite-shm`.
Anything the newer build wrote after the copy is lost.

### Declare a migration

1. Decide whether the change is additive or breaking. Prefer an additive form,
   such as a new column the old one is copied into, when it keeps the change
   useful.
2. Give the migration a name that is unique across the daemon. Prefix an
   extension's migration with the extension's name.
   [`migration_names_test`](../apps/albedo/test/albedo/records/storage/migration/migration_names_test.gleam)
   checks uniqueness.
3. Put a core migration in `migrations.steps` with its compatibility. Declare an
   extension migration as `extension.SchemaMigration` or
   `extension.DataMigration`, each with a name and compatibility. See
   [extension migrations](extensions.md#migrations).
4. Put a breaking change in a declared migration, because a table initialiser's
   rewrite is not recorded.

Never rename a migration or reuse a name. Once a home records a name, every
later build must know it. When you remove a breaking migration's declaration,
move its name to `retired` in
[migrations.gleam](../apps/albedo/src/albedo/records/storage/migrations.gleam).
This rule covers a core step, an extension migration, and every breaking
migration of an extension that is removed whole. `retired` is the one list for
every owner.

### Homes from before the record

The first build with the record runs every migration at startup, so it records
each breaking migration it knows. Homes it upgraded earlier gain those records
then. Every build with the check knows those names, so the backfill refuses no
build that has the check.

A build from before the record does not check it. Rolling a home back to such a
build is not refused, even when a later build recorded a breaking migration. The
refusal protects only rollbacks to builds that include it.

### Classification

| Migration                                                                              | Owner       | Compatibility | Reason                                                                                           |
| -------------------------------------------------------------------------------------- | ----------- | ------------- | ------------------------------------------------------------------------------------------------ |
| `image_store`                                                                          | core        | Breaking      | Transcript rows keep references to images moved into `images`.                                   |
| `transcript_classes`                                                                   | core        | Additive      | Fills the new `row_class` column and adds indexes over it.                                       |
| `transcript_kinds`                                                                     | core        | Additive      | Fills `row_kind` while rows retain text older builds read.                                       |
| `session_profiles`                                                                     | core        | Additive      | A new table, filled once and kept by triggers on rows every build writes.                        |
| `session_prompts`                                                                      | core        | Breaking      | Moves the prompt columns out of `sessions` and drops them.                                       |
| `session_context_blocks`                                                               | core        | Breaking      | Rewrites saved prompt context from rendered inputs to blocks.                                    |
| `session_prompt_frames`                                                                | core        | Breaking      | Moves prompt values out of the columns older builds read.                                        |
| `session_titles`                                                                       | core        | Additive      | Sets `auto_title_attempted`, which every build with the column reads the same way.               |
| `usage_hours`                                                                          | core        | Additive      | A new table, filled once and kept by a trigger on rows every build writes.                       |
| `pending_inputs_inbox`                                                                 | core        | Breaking      | Moves waiting inputs out of `pending_inputs`, and later inputs never go there.                   |
| `effort_names`                                                                         | core        | Breaking      | Rewrites saved `extra-low` effort names to `minimal`.                                            |
| `transcript_text`                                                                      | core        | Additive      | A new index, kept by triggers on rows every build writes.                                        |
| `transcript_sharing`                                                                   | core        | Breaking      | Dictionary frames, shared bodies and expired reasoning replace older inline values.              |
| `stats_hours`                                                                          | core        | Additive      | A new table kept by triggers; an older build reads it, but leaves the waiting rows uncounted.    |
| `cell_images`                                                                          | kernel      | Breaking      | Cell outputs keep references to images moved into `images`.                                      |
| `cell_packing`                                                                         | kernel      | Breaking      | Stores compressed source and shares output with transcript rows.                                 |
| `snapcompact_binary_columns`                                                           | snapcompact | Additive      | Adds nullable columns for PNGs and compressed text.                                              |
| `snapcompact_binary`                                                                   | snapcompact | Breaking      | Moves frame and archive values out of text columns.                                              |
| `coding_lcm_name`                                                                      | coding-lcm  | Breaking      | Renames the `lcm` extension in settings and session choices.                                     |
| `lcm_row_references`                                                                   | lcm-memory  | Additive      | Moves a range's foreign first row to the session's next own row; older builds read it as before. |
| `paperclips_title`, `paperclips_reply`, `paperclips_resolution`, `paperclips_revision` | paperclips  | Additive      | Defaulted columns.                                                                               |
| `paperclips_scope`                                                                     | paperclips  | Additive      | Drops an index that a build which wants it creates again.                                        |
| `paperclips_session`                                                                   | paperclips  | Additive      | An index over `session`, which older builds ignore.                                              |
| `work_cwd`                                                                             | work        | Additive      | A defaulted column and an index.                                                                 |
| `rolling_observation`                                                                  | rolling     | Additive      | Drops a table that cached each request's observation. An older build creates it again, empty.    |
| `schedule_revision`                                                                    | schedule    | Additive      | Defaulted columns.                                                                               |
| `webhooks_secret_ref`                                                                  | webhooks    | Breaking      | An older build reads a staged reference or a moved hook's unusable one as the HMAC key.          |
| `discord_token_ref`                                                                    | discord     | Breaking      | An older build reads a staged reference as the bot token, so those bots cannot log in.           |
| `discord_message_deleted`                                                              | discord     | Additive      | A defaulted column.                                                                              |
| `questions_settled_via`                                                                | questions   | Additive      | A defaulted column.                                                                              |
| `mcp_event_filters`                                                                    | mcp         | Additive      | Defaulted columns.                                                                               |

Two older rewrites run inside table initialisers and are not recorded. Every
build with the check includes both.
[`mail_kinds`](../apps/albedo/src/albedo/records/storage/migrations/mail_kinds.gleam)
copies the mail table and rewrites event kinds, and startup repairs remote mail
references left pointing to the retired table by older upgrades. The webhooks
`filed` upgrade in
[the webhook ledger](../extensions/webhooks/src/albedo_ext_webhooks/ledger.gleam)
posts inbox letters for deliveries that waited from before the inbox.

[`downgrade_test.py`](../e2e/scenarios/storage/downgrade_test.py) opens a home
this checkout upgraded with the
[reference build](testing.md#mixed-version-moves).
[`migration_test.gleam`](../apps/albedo/test/albedo/records/storage/migration/migration_test.gleam)
checks that a home recording an unknown breaking migration is found without
writing to it, and
[the startup refusal test](../cli/internal/localdaemon/startup_test.go) checks
the CLI's message.

## Foreign-key indexes

Make each foreign key's child columns the leading columns of an index. For a
composite key, the index prefix must contain all child columns. An
`INTEGER PRIMARY KEY` needs no separate index.

Deletion looks up referencing child rows. Without an index, that lookup scans
the child table for each deleted parent row and can block the store writer.
[`every_foreign_key_leads_an_index_test`](../apps/albedo/test/albedo/records/storage/migration/foreign_key_index_test.gleam)
checks this invariant across the schema. Preserve it when adding or changing
extension tables as well as core tables. A table keyed by session declares
`ON DELETE CASCADE` on that key, so its index also serves session deletion. See
[database access](contributing.md#use-marmot-for-database-access).

## Persisted terms

The
[transcript codec](../packages/albedo_sdk/src/albedo_sdk/transcript_codec.gleam)
keeps `pack` stable. Only a database write wraps its bytes in a
[checked frame](../packages/albedo_bytes/src/albedo_bytes/packed.gleam) when it
saves at least 16 bytes. `transcript_sharing` supersedes the retired
`transcript_payloads` migration. Read
[shared bodies](sessions.md#compressed-payloads) through
`transcript_contents.body`, including on a resumed upgrade. `raw_bytes` holds
the original length, or NULL for an uncompressed row. Use the original length
for paging, search and inline limits. Image and upload scans depend on raw tags,
so a row with such a tag in either representation stays uncompressed.

Some stored values are Erlang external terms rather than JSON or columns. Gleam
encodes a record as a tuple tagged with its constructor's name, never its
module's, so moving or renaming a module keeps the stored bytes readable as long
as the constructor names, their field order, and their arity stay the same. Do
not change any of those three properties for a type listed below. Add a new
layout instead and keep decoding the old one, as each decoder here does.

Every decoder reads with `binary_to_term`'s `safe` option, which refuses an atom
the VM has not created yet. A constructor's atom exists once a module whose code
names it is loaded. A daemon preloads most modules first, but a storage
migration, a helper VM, or a module rename can leave a decoder ahead of the
module that names an atom, and the row then reads as invalid.

A decoder whose terms hold another module's constructors calls that module's
`preload()` before it decodes. `preload()` is a no-op whose call loads the
module, turning a rename into a compile error at the call rather than a decode
failure at run time. Bind its result with `let _ =`, because Gleam treats the
call as pure.

| Term and where it is stored                       | Decoder                                                                                                                  | Persisted layouts                                                                                                                                                                                                                               | Constructors from other modules, loaded first                                                                                                           | Fixture families                                  |
| ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------- |
| `submission.Submission`, an inbox row's `payload` | [`submission.decode`](../apps/albedo/src/albedo/records/storage/submission.gleam)                                        | The record with 7, 8, 9, or 10 fields, before title text, attached files, and a skill load                                                                                                                                                      | `albedo_model` (images), `letter` (mail kinds, stop reasons, input forms), `operations` (attached files), `sdk/skills/catalog` (skill loads and scopes) | `submission`                                      |
| An operation's saved display                      | [`operations.decode_display`](../apps/albedo/src/albedo/records/storage/operations.gleam)                                | `{display, ...}` with 5 fields and one image as an option, or 5, 6, or 7 fields with an image list                                                                                                                                              | None. `operations` names every tag it holds.                                                                                                            | `display`                                         |
| Transcript rows and image fit rows                | [`transcript_codec`](../packages/albedo_sdk/src/albedo_sdk/transcript_codec.gleam) `unpack`, `unpack_fit`, `unpack_list` | Version 1, `{1, Row}`. A user image row holds a list of images, or one before messages held several. A tool output holds 2 fields before tool images. An image is `{image, ...}` with 6 fields, or `{clip, ...}` with 7 for a clip with options | `image_codec` (packed images, `{stored_data, Hash, Size}`, `{clip_options, Fps}`)                                                                       | `transcript`, `transcript-fit`, `transcript-list` |
| Kernel cell results and traces                    | [`cell_codec`](../apps/albedo/src/albedo/kernel/cell_codec.gleam) `unpack`, `unpack_trace`                               | Version 1. An outcome holds 9 fields, 8 before timing, or 6 before images. An error is `busy`, `lost`, `{invalid, _}`, or `{unavailable, _}`. Images match transcript rows                                                                      | `image_codec` (packed images). `cell_codec` names the outcome, status, and error tags itself                                                            | `cell`, `cell-trace`                              |
| The MCP catalogue, `mcp_catalogues`               | [`catalogue.saved`](../extensions/mcp/src/albedo_ext_mcp/catalog/catalogue.gleam)                                        | Version 2 uses atom-keyed maps, whose atoms the decoder creates first. A tool's optional `title`, `annotations` and `output_schema` keys appear only when it has them, and the summary's `skills` key only when the server serves skills        | None                                                                                                                                                    | `mcp`                                             |
| Memory import receipts                            | [`files.decode_receipt`](../extensions/memory/src/albedo_ext_memory/files.gleam)                                         | Version 1 uses `{done, Sources}` or `{pending, Sources, Before, After}`                                                                                                                                                                         | None                                                                                                                                                    | `memory`                                          |
| The models.dev index beside the catalog           | [`catalog_cache.catalog`](../packages/albedo_models_dev/src/albedo_models_dev/catalog_cache.gleam)                       | Version 4, `{4, Revision, Index, Providers}`, and version 3, which kept the index and providers in a map                                                                                                                                        | None. Uses tuples, binaries, and the atoms `null`, `index`, and `providers`.                                                                            | `models-index`                                    |

Three other decoders read terms with no constructor that a move could rename, so
they have no fixtures:

- [`albedo_file/journal`](../packages/albedo_file/src/albedo_file/journal.gleam)
  reads the settings recovery record, version 1, `{Tag, 1, Files}`. It creates
  the tag atom from the journal's name before it decodes, and the files are a
  map of binaries.
- [`active_output_store`](../apps/albedo/src/albedo/records/storage/active_output_store.gleam)
  reads its byte total, an integer, and each segment's metadata, a map whose
  keys are atoms the store itself names. It decodes a segment's owner process
  only after it checks the segment belongs to this VM.
- [`extension_cache`](../apps/albedo/src/albedo/assembly/composition/extension_cache.gleam)
  reads `.extensions.etf` without `safe`. It holds function captures, which only
  the build that wrote them can run. It is keyed on a digest of every
  application in that build, the SDK's and other packages' included, which the
  seal writes to `.extensions-key`, so any other build, or a build whose
  packages changed, discards it.

Other external-term values are hashed rather than decoded, including the
compaction, capability, skill, instruction, catalog, and MCP server
fingerprints, the selection digest, and memory import keys. The same three rules
keep a saved hash stable. Port messages that `kernel/native` and `signal_helper`
read, and the certificates `trust` reads, are not stored.

[persisted_terms_test.py](../test/harness/daemon/persisted_terms_test.py)
decodes each fixture under
[apps/albedo/test/fixtures/persisted-terms](../apps/albedo/test/fixtures/persisted-terms)
as the first thing a fresh VM does, with no boot list and no daemon, and
compares the result with what the same build decoded once every module was
loaded. Funs, such as a stored image's reader, compare as equal.

The fixtures were recorded on `main` before any module moved, by
[record_persisted_terms.gleam](../apps/albedo/test/albedo/manual/record_persisted_terms.gleam)
and the test's `--record`. Do not re-record them after a move or rename, because
a failure there is the incompatibility the test exists to catch. When a move
renames a decoder's module, update the decoder's name in the test. When a new
persisted layout or term appears, record its fixture on a build from before any
rename that affects it, and add a row above.

## Migration test inventory

Keep an upgrade scenario while its old format remains supported, because a fresh
database does not exercise that path. The normal test gate is described in
[test execution](testing.md).

Most upgrades are checked in process on
[apps/albedo/test/fixtures/reference-store](../apps/albedo/test/fixtures/reference-store),
a store the [reference build](testing.md#mixed-version-moves) wrote. Its rows
and payloads, including waiting inputs and saved prompts in the form before
context blocks, come from that build, never from current code.
[record_reference_store.py](../test/manual/record_reference_store.py) records
it. Re-record only when the pin moves, and extend the recorder rather than
seeding old rows with current code.

[migration_fixture_test](../apps/albedo/test/albedo/records/storage/migration_fixture_test.gleam)
and
[reference_store_test](../apps/albedo/test/albedo/records/storage/migration/reference_store_test.gleam)
copy that store back to the layout a release before each upgrade left, run the
upgrade, and run it again to verify that the second run changes nothing.

[migration_test](../apps/albedo/test/albedo/records/storage/migration/migration_test.gleam)
runs installed extensions' migrations in their phases, including those of
extensions installed but disabled, and
[image_store_test](../apps/albedo/test/albedo/records/storage/media/image_store_test.gleam)
moves image payloads older than the reference build.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Durable operation admission](operations.md)
- [Test execution](testing.md)
- [The detached kernel](kernel.md)
- [Extension migrations](extensions.md#migrations)
- [Moves between versions](workspaces.md#moves-between-versions)
- [Workspace packages](workspace-packages.md)
