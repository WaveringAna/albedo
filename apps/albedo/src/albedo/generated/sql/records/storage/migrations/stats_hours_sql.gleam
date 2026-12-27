import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/migrations/stats_hours/sql/progress.sql
pub type ProgressRow {
  ProgressRow(done: Int, total: Int, pending: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/migrations/stats_hours/sql/next_source.sql
pub type SourceRow {
  SourceRow(source: String, counted_through: Int, watermark: Int)
}

/// Shared return type for queries in this directory:
///   src/albedo/records/storage/migrations/stats_hours/sql/span_calls.sql
///   src/albedo/records/storage/migrations/stats_hours/sql/span_cells.sql
///   src/albedo/records/storage/migrations/stats_hours/sql/span_sessions.sql
///   src/albedo/records/storage/migrations/stats_hours/sql/span_transcript.sql
///   src/albedo/records/storage/migrations/stats_hours/sql/span_turns.sql
pub type SpanRow {
  SpanRow(through: Option(Int), rows: Int)
}

fn progress_row_decoder() -> decode.Decoder(ProgressRow) {
  use done <- decode.field(0, decode.int)
  use total <- decode.field(1, decode.int)
  use pending <- decode.field(2, decode.int)
  decode.success(ProgressRow(done:, total:, pending:))
}

fn source_row_decoder() -> decode.Decoder(SourceRow) {
  use source <- decode.field(0, decode.string)
  use counted_through <- decode.field(1, decode.int)
  use watermark <- decode.field(2, decode.int)
  decode.success(SourceRow(source:, counted_through:, watermark:))
}

fn span_row_decoder() -> decode.Decoder(SpanRow) {
  use through <- decode.field(0, decode.optional(decode.int))
  use rows <- decode.field(1, decode.int)
  decode.success(SpanRow(through:, rows:))
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/advance.sql
pub fn advance(
  db db: sqlight.Connection,
  through through: Int,
  rows rows: Int,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE stats_backfill SET counted_through = @through, done = MIN(total, done + @rows) WHERE source = @source",
    on: db,
    with: [sqlight.int(through), sqlight.int(rows), sqlight.text(source)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/backfill_calls.sql
pub fn backfill_calls(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT t.timestamp/3600000*3600000, 'tool', c.name, COUNT(*) FROM transcript_calls c JOIN transcript t ON t.seq=c.seq JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE c.rowid > @after AND c.rowid <= @through AND t.timestamp IS NOT NULL GROUP BY 1, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [sqlight.int(after), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/backfill_cells.sql
pub fn backfill_cells(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT unixepoch(c.created_at)/3600*3600000, 'cell', '', COUNT(*) FROM cells c WHERE c.rowid > @after AND c.rowid <= @through AND unixepoch(c.created_at) IS NOT NULL AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=c.session AND s.stage='importing') GROUP BY 1 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [sqlight.int(after), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/backfill_sessions.sql
pub fn backfill_sessions(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT created/3600000*3600000, 'session', cwd, COUNT(*) FROM ( SELECT s.cwd, COALESCE(s.created_at, s.activity_at, (SELECT t.timestamp FROM transcript t WHERE t.session=s.id AND t.timestamp IS NOT NULL ORDER BY t.seq LIMIT 1)) AS created FROM sessions s WHERE s.rowid > @after AND s.rowid <= @through AND s.stage<>'importing' ) WHERE created IS NOT NULL GROUP BY 1, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [sqlight.int(after), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/backfill_transcript.sql
pub fn backfill_transcript(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms, kind, '', SUM(count) FROM ( SELECT t.timestamp/3600000*3600000 AS hour_ms, CASE WHEN t.row_class<>'user' THEN 'thought' WHEN NOT json_valid(t.row_kind) OR EXISTS(SELECT 1 FROM session_family f WHERE f.session=t.session) THEN NULL WHEN json_extract(t.row_kind,'$.kind')='said' AND json_extract(t.row_kind,'$.shown') IS NULL THEN 'typed' WHEN json_extract(t.row_kind,'$.kind')='note' AND json_extract(t.row_kind,'$.origin')='note' AND substr(json_extract(t.row_kind,'$.body'),1,36)='The user stopped this response here.' THEN 'stop' END AS kind, CASE WHEN t.row_class='user' THEN 1 ELSE t.thought_ms END AS count FROM transcript t JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE t.seq > @after AND t.seq <= @through AND t.timestamp IS NOT NULL AND (t.row_class='user' AND t.row_kind IS NOT NULL OR t.thought_ms>0) ) WHERE kind IS NOT NULL GROUP BY 1, 2 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [sqlight.int(after), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/backfill_turns.sql
pub fn backfill_turns(
  db db: sqlight.Connection,
  after after: Int,
  through through: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms, kind, name, SUM(count) FROM ( SELECT i.started_at/3600000*3600000 AS hour_ms, 'turn' AS kind, '' AS name, 1 AS count FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing' WHERE i.rowid > @after AND i.rowid <= @through UNION ALL SELECT i.started_at/3600000*3600000, 'ended', i.state, 1 FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing' WHERE i.rowid > @after AND i.rowid <= @through AND i.state<>'running' ) GROUP BY 1, 2, 3 ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count",
    on: db,
    with: [sqlight.int(after), sqlight.int(through)],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/maintain_stats_hours.sql
pub fn maintain_stats_hours(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/records/storage/migrations/stats_hours/sql/maintain_stats_hours.sql",
      "-- Each trigger skips a row the backfill has still to reach, which it counts\n-- itself, so no row counts twice.\nDROP TRIGGER IF EXISTS transcript_stats;\nDROP TRIGGER IF EXISTS transcript_calls_stats;\nDROP TRIGGER IF EXISTS input_turns_stats;\nDROP TRIGGER IF EXISTS input_turns_ended_stats;\nDROP TRIGGER IF EXISTS cells_stats;\nDROP TRIGGER IF EXISTS sessions_stats;\nCREATE TRIGGER transcript_stats AFTER INSERT ON transcript WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='transcript' AND NEW.seq>b.counted_through AND NEW.seq<=b.watermark) AND (NEW.timestamp IS NOT NULL AND (NEW.row_class='user' AND NEW.row_kind IS NOT NULL OR NEW.thought_ms>0)) BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT hour_ms,kind,'',count FROM (SELECT NEW.timestamp/3600000*3600000 AS hour_ms,CASE WHEN NEW.row_class<>'user' THEN 'thought' WHEN NOT json_valid(NEW.row_kind) OR EXISTS(SELECT 1 FROM session_family f WHERE f.session=NEW.session) THEN NULL WHEN json_extract(NEW.row_kind,'$.kind')='said' AND json_extract(NEW.row_kind,'$.shown') IS NULL THEN 'typed' WHEN json_extract(NEW.row_kind,'$.kind')='note' AND json_extract(NEW.row_kind,'$.origin')='note' AND substr(json_extract(NEW.row_kind,'$.body'),1,36)='The user stopped this response here.' THEN 'stop' END AS kind,CASE WHEN NEW.row_class='user' THEN 1 ELSE NEW.thought_ms END AS count FROM sessions s WHERE s.id=NEW.session AND s.stage<>'importing' AND NEW.timestamp>=COALESCE(s.created_at,0)) WHERE kind IS NOT NULL ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER transcript_calls_stats AFTER INSERT ON transcript_calls WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='transcript_calls' AND NEW.rowid>b.counted_through AND NEW.rowid<=b.watermark) BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT t.timestamp/3600000*3600000,'tool',NEW.name,1 FROM transcript t JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0) WHERE t.seq=NEW.seq AND t.timestamp IS NOT NULL ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER input_turns_stats AFTER INSERT ON input_turns WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='input_turns' AND NEW.rowid>b.counted_through AND NEW.rowid<=b.watermark) BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT NEW.started_at/3600000*3600000,k.kind,k.name,1 FROM (SELECT 'turn' AS kind,'' AS name UNION ALL SELECT 'ended',NEW.state WHERE NEW.state<>'running') AS k JOIN sessions s ON s.id=NEW.session AND s.stage<>'importing' WHERE true ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER input_turns_ended_stats AFTER UPDATE OF state ON input_turns WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='input_turns' AND NEW.rowid>b.counted_through AND NEW.rowid<=b.watermark) AND (OLD.state='running' AND NEW.state<>'running') BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT NEW.started_at/3600000*3600000,'ended',NEW.state,1 FROM sessions s WHERE s.id=NEW.session AND s.stage<>'importing' ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER cells_stats AFTER INSERT ON cells WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='cells' AND NEW.rowid>b.counted_through AND NEW.rowid<=b.watermark) AND (unixepoch(NEW.created_at) IS NOT NULL) BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) SELECT unixepoch(NEW.created_at)/3600*3600000,'cell','',1 WHERE NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=NEW.session AND s.stage='importing') ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;\nCREATE TRIGGER sessions_stats AFTER INSERT ON sessions WHEN NOT EXISTS(SELECT 1 FROM stats_backfill b WHERE b.source='sessions' AND NEW.rowid>b.counted_through AND NEW.rowid<=b.watermark) AND (NEW.stage<>'importing') BEGIN INSERT INTO stats_hours(hour_ms,kind,name,count) VALUES(COALESCE(NEW.created_at,CAST(unixepoch('subsec')*1000 AS INTEGER))/3600000*3600000,'session',NEW.cwd,1) ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count; END;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/mark_pending.sql
pub fn mark_pending(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR REPLACE INTO stats_backfill(source, counted_through, watermark, done, total) SELECT 'input_turns', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM input_turns UNION ALL SELECT 'sessions', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM sessions UNION ALL SELECT 'cells', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM cells UNION ALL SELECT 'transcript_calls', 0, COALESCE(MAX(rowid), 0), 0, COUNT(*) FROM transcript_calls UNION ALL SELECT 'transcript', 0, COALESCE(MAX(seq), 0), 0, COUNT(*) FROM transcript",
    on: db,
    with: [],
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/next_source.sql
pub fn next_source(
  db db: sqlight.Connection,
) -> Result(List(SourceRow), String) {
  albedo_sqlite.rows(
    "SELECT source, counted_through, watermark FROM stats_backfill WHERE counted_through < watermark ORDER BY CASE source WHEN 'input_turns' THEN 0 WHEN 'sessions' THEN 1 WHEN 'cells' THEN 2 WHEN 'transcript_calls' THEN 3 ELSE 4 END LIMIT 1",
    on: db,
    with: [],
    expecting: source_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/progress.sql
pub fn progress(
  db db: sqlight.Connection,
) -> Result(List(ProgressRow), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(SUM(done), 0), COALESCE(SUM(total), 0), COALESCE(SUM(counted_through < watermark), 0) FROM stats_backfill",
    on: db,
    with: [],
    expecting: progress_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/span_calls.sql
pub fn span_calls(
  db db: sqlight.Connection,
  after after: Int,
  watermark watermark: Int,
  limit limit: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT MAX(id), COUNT(*) FROM ( SELECT rowid AS id FROM transcript_calls WHERE rowid > @after AND rowid <= @watermark ORDER BY rowid LIMIT @limit )",
    on: db,
    with: [sqlight.int(after), sqlight.int(watermark), sqlight.int(limit)],
    expecting: span_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/span_cells.sql
pub fn span_cells(
  db db: sqlight.Connection,
  after after: Int,
  watermark watermark: Int,
  limit limit: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT MAX(id), COUNT(*) FROM ( SELECT rowid AS id FROM cells WHERE rowid > @after AND rowid <= @watermark ORDER BY rowid LIMIT @limit )",
    on: db,
    with: [sqlight.int(after), sqlight.int(watermark), sqlight.int(limit)],
    expecting: span_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/span_sessions.sql
pub fn span_sessions(
  db db: sqlight.Connection,
  after after: Int,
  watermark watermark: Int,
  limit limit: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT MAX(id), COUNT(*) FROM ( SELECT rowid AS id FROM sessions WHERE rowid > @after AND rowid <= @watermark ORDER BY rowid LIMIT @limit )",
    on: db,
    with: [sqlight.int(after), sqlight.int(watermark), sqlight.int(limit)],
    expecting: span_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/span_transcript.sql
pub fn span_transcript(
  db db: sqlight.Connection,
  after after: Int,
  watermark watermark: Int,
  limit limit: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT MAX(id), COUNT(*) FROM ( SELECT seq AS id FROM transcript WHERE seq > @after AND seq <= @watermark ORDER BY seq LIMIT @limit )",
    on: db,
    with: [sqlight.int(after), sqlight.int(watermark), sqlight.int(limit)],
    expecting: span_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/span_turns.sql
pub fn span_turns(
  db db: sqlight.Connection,
  after after: Int,
  watermark watermark: Int,
  limit limit: Int,
) -> Result(List(SpanRow), String) {
  albedo_sqlite.rows(
    "SELECT MAX(id), COUNT(*) FROM ( SELECT rowid AS id FROM input_turns WHERE rowid > @after AND rowid <= @watermark ORDER BY rowid LIMIT @limit )",
    on: db,
    with: [sqlight.int(after), sqlight.int(watermark), sqlight.int(limit)],
    expecting: span_row_decoder(),
  )
}

/// Generated from src/albedo/records/storage/migrations/stats_hours/sql/trigger_state.sql
pub fn trigger_state(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COALESCE(( SELECT CASE WHEN sql LIKE '%stats_backfill%' THEN 2 ELSE 1 END FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_stats' ), 0) AS state",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
