-- albedo: script
CREATE TABLE IF NOT EXISTS cells (
      id TEXT PRIMARY KEY, session TEXT NOT NULL, source TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('saved','finished')),
      started INTEGER NOT NULL DEFAULT 0 CHECK(started IN (0,1)),
      parent TEXT REFERENCES cells(id),
      payload BLOB,
      created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')),
      CHECK((status='saved' AND payload IS NULL) OR (status='finished' AND payload IS NOT NULL))
    ); CREATE INDEX IF NOT EXISTS cells_session ON cells(session); CREATE INDEX IF NOT EXISTS cells_unfinished ON cells(session) WHERE status='saved' AND started=1; CREATE INDEX IF NOT EXISTS cells_images ON cells(session) WHERE payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0; CREATE INDEX IF NOT EXISTS cells_parent ON cells(parent) WHERE parent IS NOT NULL; CREATE TABLE IF NOT EXISTS cell_traces(id TEXT PRIMARY KEY REFERENCES cells(id),payload BLOB NOT NULL);

CREATE TABLE IF NOT EXISTS cell_host_media (
  receipt TEXT PRIMARY KEY NOT NULL,
  session TEXT NOT NULL,
  cell TEXT NOT NULL REFERENCES cells(id) ON DELETE CASCADE,
  payload BLOB NOT NULL,
  expires_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS cell_host_media_cell ON cell_host_media(cell);
CREATE INDEX IF NOT EXISTS cell_host_media_session ON cell_host_media(session);
CREATE INDEX IF NOT EXISTS cell_host_media_expiry ON cell_host_media(expires_at);
