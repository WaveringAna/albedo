CREATE TRIGGER IF NOT EXISTS transcript_text_update AFTER UPDATE OF payload ON transcript
WHEN NEW.payload_id IS NULL BEGIN DELETE FROM transcript_text WHERE rowid=OLD.seq; INSERT OR IGNORE INTO transcript_text_pending(seq) VALUES(NEW.seq); END;
