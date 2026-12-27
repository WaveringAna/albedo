-- albedo: script
CREATE TABLE IF NOT EXISTS transcript_links(since INTEGER NOT NULL);
INSERT INTO transcript_links(since)
SELECT (SELECT COALESCE(MAX(seq),0) FROM transcript)
WHERE NOT EXISTS (SELECT 1 FROM transcript_links);
CREATE INDEX IF NOT EXISTS transcript_unsent ON transcript(session,seq) WHERE first_sent_by IS NULL;
UPDATE sessions SET transcript_count=(SELECT COUNT(*) FROM transcript WHERE session=sessions.id)
WHERE transcript_count IS NULL;
CREATE TRIGGER IF NOT EXISTS transcript_summary_insert AFTER INSERT ON transcript BEGIN UPDATE sessions SET transcript_count=COALESCE(transcript_count,0)+1 WHERE id=NEW.session; END; CREATE TRIGGER IF NOT EXISTS transcript_summary_delete AFTER DELETE ON transcript BEGIN UPDATE sessions SET transcript_count=transcript_count-1 WHERE id=OLD.session; END;
DROP INDEX IF EXISTS transcript_calls_pending;
DROP INDEX IF EXISTS transcript_summary_pending;
CREATE INDEX IF NOT EXISTS transcript_entries_pending ON transcript(seq) WHERE calls_indexed=0 OR summary_indexed=0;
CREATE TABLE IF NOT EXISTS transcript_rewrites(id INTEGER PRIMARY KEY AUTOINCREMENT, session TEXT NOT NULL, seq INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS transcript_rewrites_position ON transcript_rewrites(session, seq);
CREATE TRIGGER IF NOT EXISTS transcript_rewrite_update AFTER UPDATE OF session,seq,payload,timestamp,provider,thought_ms,phase,stamped,row_class ON transcript BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_rewrite_delete AFTER DELETE ON transcript BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_rewrite_insert AFTER INSERT ON transcript WHEN EXISTS(SELECT 1 FROM transcript WHERE session=NEW.session AND seq>NEW.seq) BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_rewrites_forget AFTER DELETE ON sessions BEGIN DELETE FROM transcript_rewrites WHERE session=OLD.id; END;
