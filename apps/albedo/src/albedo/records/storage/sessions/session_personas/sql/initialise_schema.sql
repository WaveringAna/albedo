-- albedo: script
CREATE TABLE IF NOT EXISTS session_personas(
  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  seq INTEGER NOT NULL,
  snapshot TEXT,
  metadata TEXT,
  PRIMARY KEY(session,seq)
);
