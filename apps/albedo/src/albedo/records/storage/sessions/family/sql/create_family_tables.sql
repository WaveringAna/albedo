-- albedo: script
CREATE TABLE IF NOT EXISTS session_family (
 session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
 parent TEXT NOT NULL REFERENCES sessions(id),
 name TEXT NOT NULL,
 depth INTEGER NOT NULL CHECK(depth >= 1),
 created_at INTEGER NOT NULL,
 closed_at INTEGER,
 UNIQUE(parent,name)
);
CREATE INDEX IF NOT EXISTS session_family_parent ON session_family(parent);
CREATE TABLE IF NOT EXISTS family_remote (
 session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
 member TEXT NOT NULL,
 relation TEXT NOT NULL CHECK(relation IN ('parent','child','sibling')),
 name TEXT NOT NULL,
 peer TEXT NOT NULL,
 host TEXT NOT NULL,
 PRIMARY KEY(session,member)
) WITHOUT ROWID;
CREATE VIEW IF NOT EXISTS unused_acp_candidates AS
SELECT id, created_at FROM sessions
WHERE acp=1 AND input_order=0
  AND NOT EXISTS (SELECT 1 FROM transcript WHERE session=sessions.id)
  AND deletion_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM session_family WHERE parent=sessions.id);
