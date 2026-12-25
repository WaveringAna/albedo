-- albedo: script
-- A session whose transcript has vectors, or is getting them. Rows after `low`
-- through `high` have theirs. The ID is never used again, so places a deleted
-- session left are not taken for another's.
CREATE TABLE IF NOT EXISTS ask_sessions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  session TEXT NOT NULL UNIQUE REFERENCES sessions(id) ON DELETE CASCADE,
  profile TEXT NOT NULL,
  model TEXT NOT NULL,
  low INTEGER NOT NULL,
  high INTEGER NOT NULL
);
-- One vector per distinct text and model, which `hash` covers both of.
CREATE TABLE IF NOT EXISTS ask_vectors (
  id INTEGER PRIMARY KEY,
  hash BLOB NOT NULL UNIQUE,
  places INTEGER NOT NULL DEFAULT 0,
  vector BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS ask_places (
  ask_session INTEGER NOT NULL,
  seq INTEGER NOT NULL,
  line INTEGER NOT NULL,
  vector_id INTEGER NOT NULL,
  PRIMARY KEY(ask_session, seq, line)
) WITHOUT ROWID;
-- Sessions whose places are still to be deleted, a few at a time.
CREATE TABLE IF NOT EXISTS ask_dropped (id INTEGER PRIMARY KEY);
CREATE TRIGGER IF NOT EXISTS ask_sessions_drop AFTER DELETE ON ask_sessions
BEGIN
  INSERT INTO ask_dropped(id) VALUES(OLD.id);
END;
CREATE TRIGGER IF NOT EXISTS ask_places_add AFTER INSERT ON ask_places
BEGIN
  UPDATE ask_vectors SET places=places+1 WHERE id=NEW.vector_id;
END;
CREATE TRIGGER IF NOT EXISTS ask_places_remove AFTER DELETE ON ask_places
BEGIN
  UPDATE ask_vectors SET places=places-1 WHERE id=OLD.vector_id;
  DELETE FROM ask_vectors WHERE id=OLD.vector_id AND places=0;
END;
