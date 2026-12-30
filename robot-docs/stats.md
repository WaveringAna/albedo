# Stats and wrapped

`GET /stats` reports what a daemon remembers doing, for a calendar year of the
client's or for all time. `GET /wrapped` serves the yearly recap built from the
same report plus a kaomoji count, and `PUT` and `DELETE /wrapped/{year}/seen`
record whether the person has been shown it. The routes need capability
`stats: 1`. The [OpenAPI contract](../docs/openapi.yaml) owns the fields and
bounds. The daemon returns facts only, and each client writes its own words
around them.

## Owners

- [`usage/stats.gleam`](../apps/albedo/src/albedo/records/usage/stats.gleam)
  builds the report from the hourly counts, the session and family rows, and the
  extensions' stats contributions.
- [`usage/wrapped.gleam`](../apps/albedo/src/albedo/records/usage/wrapped.gleam)
  keeps the yearly snapshot, its background job, and the seen flag.
- [`usage/kaomoji.gleam`](../apps/albedo/src/albedo/records/usage/kaomoji.gleam)
  recognises kaomoji in assistant text and tallies them.
- [`migrations/stats_hours.gleam`](../apps/albedo/src/albedo/records/storage/migrations/stats_hours.gleam)
  installs the triggers that keep the hourly counts and backfills older history
  in the background.
- [`http_resources.gleam`](../apps/albedo/src/albedo/http/configuration/http_resources.gleam)
  parses the parameters and encodes the generated `albedo_wire` records.

## Hourly counts

A report never reads the transcript. It reads `stats_hours`, one row per UTC
hour, kind and name, which triggers keep as rows are written.

| Kind      | Name      | Counted from                                                 |
| --------- | --------- | ------------------------------------------------------------ |
| `typed`   |           | a `said` transcript row with no `shown` text                 |
| `stop`    |           | the note that says the user stopped a response               |
| `thought` |           | the row's `thought_ms`, summed                               |
| `turn`    |           | an `input_turns` row, at its start                           |
| `ended`   | its state | an `input_turns` row leaving `running`, or inserted finished |
| `cell`    |           | a `cells` row                                                |
| `tool`    | its name  | a `transcript_calls` row, at its transcript row's time       |
| `session` | its `cwd` | a `sessions` row, at `created_at`                            |

A row counts where its session was worked in on this daemon:

- Rows of a session in the `importing` stage do not count, as in
  [`usage_hours`](provider-requests.md). Activating the import later does not
  count them either.
- A transcript row older than its session's `created_at` does not count. A fork
  or a rewind's archive copies earlier rows into a new session with their old
  times, and those rows were already counted in the source.
- `typed` and `stop` count only in sessions without a `session_family` row, so
  agent tasks, letters, notes and scheduled prompts are not the person's
  messages.

Like `usage_hours`, deleting a session leaves its counts, so a year's report
keeps what was done in it. The backfill dates a session from before `created_at`
by `activity_at` or its first transcript row.

The report reads provider totals and models from `usage_hours`, subagents from
`session_family`, and the longest sessions from `sessions.transcript_count`.
Hours are UTC, so a half-hour zone puts the hour that straddles its midnight in
the earlier day, as `GET /usage` does. Days, the punchcard and streaks follow
`utc_offset_minutes`. A streak counts consecutive days with a turn.

### Backfill

The `stats_hours` migration keeps startup fast. In one transaction it records a
watermark for each source table in `stats_backfill`, the largest row id that
exists, and installs the triggers. Each trigger skips a row whose id lies
between its table's `counted_through` and watermark, so a row counts either
through its trigger or through the backfill, never both. That covers a turn that
ends after the upgrade but before the backfill reaches it: the backfill counts
it with its final state.

After `startup: starting services`, the registry starts `stats_hours.drain` at
low priority. It counts the waiting rows in chunks, `input_turns`, `sessions`,
`cells`, `transcript_calls` then `transcript`. One chunk is one write
transaction that adds the chunk's counts and advances `counted_through` and
`done`, so a crash keeps or loses the chunk whole and the next start resumes
where the last committed chunk ended. Each table's first chunk is 200 rows. Its
later chunks are sized from the last one's store time to hold the store for
about 25 ms, growing at most by half each time, with a 5 ms pause between
chunks. When nothing waits, the drainer logs at debug level
`stats: counted older history in <n> chunks, <ms> ms, longest <ms> ms`.

The migration tells three homes apart by the `transcript_stats` trigger:

- A home without the trigger marks every existing row as waiting.
- A home with an unguarded trigger was backfilled in one blocking transaction by
  an earlier build. It is already whole. Its triggers are replaced, and nothing
  waits.
- A home with the guarded trigger is left alone, so a restart keeps the
  backfill's place.

While rows wait, `GET /stats` answers with the partial totals and `progress`
`{phase: gathering, done, total}`, counting source rows. `total` is the row
count when the migration ran. `progress` is null once every row is counted. A
session deleted before the backfill reaches it loses its uncounted rows.

## Tool names

`stats_hours` keeps the name a transcript recorded for each call. The report
renames them with the extensions' `extension.ToolNamesPlugin` contributions and
adds together the counts of recorded names that get one name, before it picks
the most called. The `mcp` extension's
[`stats.tool_names`](../extensions/mcp/src/albedo_ext_mcp/host/stats.gleam)
gives each configured server's tool the `server/tool` name `mcp.call` takes,
such as `web-extract/web_search`, from the catalogues saved in `mcp_catalogues`.
A recorded name whose hash differs, as after a server was renamed to one that
spells the same, matches by the advertised name without its hash when that names
one tool. Every other name, such as `python`, an editor server's tool or a tool
of a server no longer configured, is reported as recorded.

## Extension facts

An extension reports counts for a window with `extension.StatsPlugin`, whose
`facts` callback receives the extension's storage handle and an
`extension.StatsWindow` and returns `extension.StatsFact` values. Core never
reads the extension's tables. Every installed extension's reader runs, enabled
or not. One that fails is logged and left out. See [plugins](plugins.md).

| Extension    | Facts                                                     |
| ------------ | --------------------------------------------------------- |
| `artifacts`  | `artifacts.created`, `artifacts.versions`                 |
| `checklist`  | `checklist.checked`, among items still kept               |
| `paperclips` | `paperclips.filed`, `paperclips.resolved` by `updated_at` |
| `questions`  | `questions.asked`, through the `albedo_questions` ledger  |

## Wrapped snapshots

`wrapped_snapshots` holds one row per year: the encoded report and kaomoji
tally, the offset they were computed for, and the running job's claim.
`GET /wrapped` answers from it:

1. A job claimed less than six hours ago is running, and the status is
   `computing`.
2. A snapshot for the client's offset made less than a day ago, or made after
   the year ended, is `ready`.
3. A job for that offset that failed less than an hour ago answers `failed`.
4. Otherwise the read claims the job and starts it, and answers `computing` with
   the old snapshot, if any.

The claim is one `INSERT ... ON CONFLICT` on the writer, so concurrent reads
start one job. The job runs at low process priority and registers with
`store.stop_before_close`. It first waits for the [backfill](#backfill),
checking every 500 ms, so a snapshot never holds partial counts. Then it counts
the transcript rows, builds the report, and reads every transcript row in `seq`
order, 256 at a time with a 2 ms pause between reads. It decodes the assistant
text of rows of the year that are no older than their session. An uncompressed
tool result is skipped undecoded by its packed `tool_output` tag. A
[compressed](sessions.md#compressed-payloads) one is decoded and then skipped.

[The snapshot owner](../apps/albedo/src/albedo/records/usage/wrapped.gleam)
checks both the report and the tally with the generated `albedo_wire/usage`
codecs ([wire generator](../packages/albedo_wire/generate.sh)) before saving
them. Both must decode for a snapshot to be ready. Completed reports from before
`progress` was added read with null progress. An unreadable pair follows the
same claim and retry rules as a missing snapshot.

While the status is `computing`, `progress` says what the job waits on:
`gathering` with the backfill's rows while the backfill runs, then `counting`
with the rows the scan has read of the transcript's total. The job records its
count in `wrapped_snapshots.job_done` and `job_total` every 4096 rows. `total`
is 0 until the job has counted the rows. `progress` is null when the status is
`ready` or `failed`.

No job survives a restart, so the registry clears every claim at startup. From 1
December in the daemon's local clock, startup and each schedule tick call
`wrapped.prepare`, which reads the current year's state for the daemon's offset
and so keeps its snapshot fresh.

A year is `available` from 1 December in the client's clock, once it has 14 days
with a turn. While the backfill runs, the days are read from `input_turns`
directly, bucketed by hour as `stats_hours` buckets them, so a client knows
during gathering whether to open the loading card. `wrapped_seen` keeps the
first time a client marked it seen. `PUT` keeps that time and `DELETE` clears
it.

## Kaomoji

A kaomoji is a face of at most 24 codepoints between `(` and `)`, their
full-width forms, or `ʕ` and `ʔ`. It holds a face symbol, such as `ω`, `•` or a
combining accent, or is an ASCII eye, mouth and eye like `(^_^)`. Arms and
sparkles written against it on either side belong to it. Text inside Markdown
code, a bracket right after a word, and parentheses holding digits, quotes,
words or Japanese prose are not faces. The
[examples](../apps/albedo/test/albedo/records/usage/kaomoji_test.gleam) come
from a real home's messages.

## Tests

- [`stats_hours_test`](../apps/albedo/test/albedo/records/usage/stats_hours_test.gleam)
  compares the counts, part backfilled in small chunks between later writes and
  restarts and part kept by triggers, with a model of the rules above. It also
  resumes after a chunk that fails mid-transaction and keeps a home an older
  build backfilled whole.
- [`stats_test`](../apps/albedo/test/albedo/records/usage/stats_test.gleam)
  checks the year window, days, streaks and punchcard against Erlang's calendar.
- [`wrapped_test`](../apps/albedo/test/albedo/records/usage/wrapped_test.gleam)
  covers the job, stale offsets, availability and the seen flag, and a year
  whose job waits for the backfill while it is already offered.
