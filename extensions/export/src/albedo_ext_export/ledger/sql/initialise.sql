-- albedo: script
CREATE TABLE IF NOT EXISTS export_jobs (
 id TEXT PRIMARY KEY,
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 scope TEXT NOT NULL CHECK(scope IN ('session','turn')),
 state TEXT NOT NULL CHECK(state IN ('running','review','ready','failed','cancelled')),
 created_at INTEGER NOT NULL,
 updated_at INTEGER NOT NULL,
 first INTEGER NOT NULL,
 upper INTEGER NOT NULL,
 request_upper INTEGER NOT NULL,
 findings INTEGER NOT NULL DEFAULT 0,
 categories TEXT NOT NULL DEFAULT '[]',
 omissions TEXT NOT NULL DEFAULT '[]',
 archive_bytes INTEGER,
 archive_sha256 TEXT,
 rules_version TEXT,
 failure TEXT,
 disk_needed INTEGER,
 disk_free INTEGER,
 revision INTEGER NOT NULL DEFAULT 1,
 lines INTEGER NOT NULL DEFAULT 0,
 progress_done INTEGER NOT NULL DEFAULT 0,
 progress_total INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS export_jobs_session ON export_jobs(session,created_at);
CREATE TABLE IF NOT EXISTS export_findings (
 job TEXT NOT NULL REFERENCES export_jobs(id) ON DELETE CASCADE,
 line INTEGER NOT NULL,
 ord INTEGER NOT NULL,
 path TEXT NOT NULL,
 target TEXT NOT NULL CHECK(target IN ('value','key')),
 category TEXT NOT NULL,
 source TEXT NOT NULL CHECK(source IN ('model','rule','keep')),
 start INTEGER NOT NULL,
 stop INTEGER NOT NULL,
 PRIMARY KEY(job,line,ord)
) WITHOUT ROWID;
