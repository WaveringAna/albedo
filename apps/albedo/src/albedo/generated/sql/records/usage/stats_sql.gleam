import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/agents.sql
pub type AgentsRow {
  AgentsRow(subagents: Int, parents: Int, depth: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/days.sql
pub type DayRow {
  DayRow(day: Int, turns: Int, typed: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/kinds.sql
pub type KindRow {
  KindRow(kind: String, name: String, count: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/models.sql
pub type ModelRow {
  ModelRow(model: String, calls: Int, output_tokens: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/tools.sql
///   src/albedo/records/usage/stats/sql/workspaces.sql
pub type NameRow {
  NameRow(name: String, count: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/provider_totals.sql
pub type ProviderRow {
  ProviderRow(
    calls: Int,
    errors: Int,
    input_tokens: Int,
    cached_input_tokens: Int,
    output_tokens: Int,
    reasoning_tokens: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/longest_sessions.sql
pub type SessionRow {
  SessionRow(id: String, title: String, created_at: Option(Int), rows: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/usage/stats/sql/punchcard.sql
pub type SlotRow {
  SlotRow(weekday: Int, hour: Int, typed: Int)
}

fn agents_row_decoder() -> decode.Decoder(AgentsRow) {
  use subagents <- decode.field(0, decode.int)
  use parents <- decode.field(1, decode.int)
  use depth <- decode.field(2, decode.int)
  decode.success(AgentsRow(subagents:, parents:, depth:))
}

fn day_row_decoder() -> decode.Decoder(DayRow) {
  use day <- decode.field(0, decode.int)
  use turns <- decode.field(1, decode.int)
  use typed <- decode.field(2, decode.int)
  decode.success(DayRow(day:, turns:, typed:))
}

fn kind_row_decoder() -> decode.Decoder(KindRow) {
  use kind <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use count <- decode.field(2, decode.int)
  decode.success(KindRow(kind:, name:, count:))
}

fn model_row_decoder() -> decode.Decoder(ModelRow) {
  use model <- decode.field(0, decode.string)
  use calls <- decode.field(1, decode.int)
  use output_tokens <- decode.field(2, decode.int)
  decode.success(ModelRow(model:, calls:, output_tokens:))
}

fn name_row_decoder() -> decode.Decoder(NameRow) {
  use name <- decode.field(0, decode.string)
  use count <- decode.field(1, decode.int)
  decode.success(NameRow(name:, count:))
}

fn provider_row_decoder() -> decode.Decoder(ProviderRow) {
  use calls <- decode.field(0, decode.int)
  use errors <- decode.field(1, decode.int)
  use input_tokens <- decode.field(2, decode.int)
  use cached_input_tokens <- decode.field(3, decode.int)
  use output_tokens <- decode.field(4, decode.int)
  use reasoning_tokens <- decode.field(5, decode.int)
  decode.success(ProviderRow(
    calls:,
    errors:,
    input_tokens:,
    cached_input_tokens:,
    output_tokens:,
    reasoning_tokens:,
  ))
}

fn session_row_decoder() -> decode.Decoder(SessionRow) {
  use id <- decode.field(0, decode.string)
  use title <- decode.field(1, decode.string)
  use created_at <- decode.field(2, decode.optional(decode.int))
  use rows <- decode.field(3, decode.int)
  decode.success(SessionRow(id:, title:, created_at:, rows:))
}

fn slot_row_decoder() -> decode.Decoder(SlotRow) {
  use weekday <- decode.field(0, decode.int)
  use hour <- decode.field(1, decode.int)
  use typed <- decode.field(2, decode.int)
  decode.success(SlotRow(weekday:, hour:, typed:))
}

/// Generated from src/albedo/records/usage/stats/sql/add_wrapped_progress.sql
pub fn add_wrapped_progress(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo/records/usage/stats/sql/add_wrapped_progress.sql",
      #("wrapped_snapshots", [
        #(
          "job_done",
          "ALTER TABLE wrapped_snapshots ADD COLUMN job_done INTEGER;",
        ),
        #(
          "job_total",
          "ALTER TABLE wrapped_snapshots ADD COLUMN job_total INTEGER;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo/records/usage/stats/sql/agents.sql
pub fn agents(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(AgentsRow), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS subagents, COUNT(DISTINCT parent) AS parents, COALESCE(MAX(depth), 0) AS depth FROM session_family WHERE created_at >= @since AND created_at < @until",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: agents_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/create_stats_tables.sql
pub fn create_stats_tables(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/usage/stats/sql/create_stats_tables.sql",
      "CREATE TABLE IF NOT EXISTS stats_hours(hour_ms INTEGER NOT NULL,kind TEXT NOT NULL,name TEXT NOT NULL,count INTEGER NOT NULL,PRIMARY KEY(hour_ms,kind,name)) WITHOUT ROWID;\nCREATE TABLE IF NOT EXISTS wrapped_snapshots(year INTEGER PRIMARY KEY,utc_offset_minutes INTEGER NOT NULL DEFAULT 0,computed_at INTEGER,report TEXT,kaomoji TEXT,job_offset INTEGER,job_started_at INTEGER,failed_at INTEGER,failure TEXT);\nCREATE TABLE IF NOT EXISTS wrapped_seen(year INTEGER PRIMARY KEY,seen_at INTEGER NOT NULL);\nCREATE TABLE IF NOT EXISTS stats_backfill(source TEXT PRIMARY KEY,counted_through INTEGER NOT NULL,watermark INTEGER NOT NULL,done INTEGER NOT NULL,total INTEGER NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/usage/stats/sql/days.sql
pub fn days(
  db db: sqlight.Connection,
  offset_ms offset_ms: Int,
  since since: Int,
  until until: Int,
) -> Result(List(DayRow), String) {
  albedo_sqlite.rows(
    "SELECT (hour_ms + @offset_ms) / 86400000 AS day, SUM(CASE kind WHEN 'turn' THEN count ELSE 0 END) AS turns, SUM(CASE kind WHEN 'typed' THEN count ELSE 0 END) AS typed FROM stats_hours WHERE hour_ms >= @since AND hour_ms < @until AND kind IN ('turn', 'typed') GROUP BY 1 ORDER BY 1",
    on: db,
    with: [sqlight.int(offset_ms), sqlight.int(since), sqlight.int(until)],
    expecting: day_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/first_turn.sql
pub fn first_turn(
  db db: sqlight.Connection,
) -> Result(List(Option(Int)), String) {
  albedo_sqlite.rows(
    "SELECT MIN(started_at) AS started_at FROM input_turns",
    on: db,
    with: [],
    expecting: decode.field(0, decode.optional(decode.int), decode.success),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/kinds.sql
pub fn kinds(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(KindRow), String) {
  albedo_sqlite.rows(
    "SELECT kind, CASE kind WHEN 'ended' THEN name ELSE '' END AS name, SUM(count) AS count FROM stats_hours WHERE hour_ms >= @since AND hour_ms < @until GROUP BY 1, 2",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: kind_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/longest_sessions.sql
pub fn longest_sessions(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(SessionRow), String) {
  albedo_sqlite.rows(
    "SELECT id, title, created_at, COALESCE(transcript_count, 0) AS rows FROM sessions WHERE created_at >= @since AND created_at < @until AND stage <> 'importing' ORDER BY 4 DESC, 1 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: session_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/models.sql
pub fn models(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(ModelRow), String) {
  albedo_sqlite.rows(
    "SELECT model, SUM(calls) AS calls, SUM(output_tokens) AS output_tokens FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until GROUP BY model ORDER BY 2 DESC, 1 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: model_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/provider_totals.sql
pub fn provider_totals(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
) -> Result(List(ProviderRow), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(SUM(calls), 0) AS calls, COALESCE(SUM(errors), 0) AS errors, COALESCE(SUM(input_tokens), 0) AS input_tokens, COALESCE(SUM(cached_input_tokens), 0) AS cached_input_tokens, COALESCE(SUM(output_tokens), 0) AS output_tokens, COALESCE(SUM(reasoning_tokens), 0) AS reasoning_tokens FROM usage_hours WHERE hour_ms >= @since AND hour_ms < @until",
    on: db,
    with: [sqlight.int(since), sqlight.int(until)],
    expecting: provider_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/punchcard.sql
pub fn punchcard(
  db db: sqlight.Connection,
  offset_ms offset_ms: Int,
  since since: Int,
  until until: Int,
) -> Result(List(SlotRow), String) {
  albedo_sqlite.rows(
    "SELECT ((hour_ms + @offset_ms) / 86400000 + 3) % 7 AS weekday, (hour_ms + @offset_ms) / 3600000 % 24 AS hour, SUM(count) AS typed FROM stats_hours WHERE hour_ms >= @since AND hour_ms < @until AND kind = 'typed' GROUP BY 1, 2",
    on: db,
    with: [sqlight.int(offset_ms), sqlight.int(since), sqlight.int(until)],
    expecting: slot_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/tools.sql
pub fn tools(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(NameRow), String) {
  albedo_sqlite.rows(
    "SELECT name, SUM(count) AS count FROM stats_hours WHERE hour_ms >= @since AND hour_ms < @until AND kind = 'tool' GROUP BY name ORDER BY 2 DESC, 1 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: name_row_decoder(),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/turn_days.sql
pub fn turn_days(
  db db: sqlight.Connection,
  offset_ms offset_ms: Int,
  since since: Int,
  until until: Int,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(DISTINCT (i.started_at / 3600000 * 3600000 + @offset_ms) / 86400000) FROM input_turns i JOIN sessions s ON s.id = i.session AND s.stage <> 'importing' WHERE i.started_at / 3600000 * 3600000 >= @since AND i.started_at / 3600000 * 3600000 < @until",
    on: db,
    with: [sqlight.int(offset_ms), sqlight.int(since), sqlight.int(until)],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo/records/usage/stats/sql/workspaces.sql
pub fn workspaces(
  db db: sqlight.Connection,
  since since: Int,
  until until: Int,
  page_size page_size: Int,
) -> Result(List(NameRow), String) {
  albedo_sqlite.rows(
    "SELECT name, SUM(count) AS count FROM stats_hours WHERE hour_ms >= @since AND hour_ms < @until AND kind = 'session' GROUP BY name ORDER BY 2 DESC, 1 LIMIT @page_size",
    on: db,
    with: [sqlight.int(since), sqlight.int(until), sqlight.int(page_size)],
    expecting: name_row_decoder(),
  )
}
