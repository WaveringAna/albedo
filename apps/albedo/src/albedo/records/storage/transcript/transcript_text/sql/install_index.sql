-- albedo: script
CREATE VIRTUAL TABLE transcript_text USING fts5(text,tokenize='trigram',detail='none',content='',contentless_delete=1);
INSERT INTO transcript_text(transcript_text,rank) VALUES('automerge',8);
CREATE TABLE IF NOT EXISTS transcript_text_pending(seq INTEGER PRIMARY KEY);
INSERT INTO transcript_text_pending(seq) SELECT seq FROM transcript;
CREATE TRIGGER IF NOT EXISTS transcript_text_insert AFTER INSERT ON transcript BEGIN INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_text_update AFTER UPDATE OF payload ON transcript BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;
CREATE TRIGGER IF NOT EXISTS transcript_text_delete AFTER DELETE ON transcript BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; DELETE FROM transcript_text_pending WHERE seq=OLD.seq; END;
