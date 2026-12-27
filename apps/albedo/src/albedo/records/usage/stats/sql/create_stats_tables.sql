-- albedo: script
CREATE TABLE IF NOT EXISTS stats_hours(hour_ms INTEGER NOT NULL,kind TEXT NOT NULL,name TEXT NOT NULL,count INTEGER NOT NULL,PRIMARY KEY(hour_ms,kind,name)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS wrapped_snapshots(year INTEGER PRIMARY KEY,utc_offset_minutes INTEGER NOT NULL DEFAULT 0,computed_at INTEGER,report TEXT,kaomoji TEXT,job_offset INTEGER,job_started_at INTEGER,failed_at INTEGER,failure TEXT);
CREATE TABLE IF NOT EXISTS wrapped_seen(year INTEGER PRIMARY KEY,seen_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS stats_backfill(source TEXT PRIMARY KEY,counted_through INTEGER NOT NULL,watermark INTEGER NOT NULL,done INTEGER NOT NULL,total INTEGER NOT NULL);
