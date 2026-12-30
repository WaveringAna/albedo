CREATE TRIGGER IF NOT EXISTS transcript_rewrite_update AFTER UPDATE OF session,seq,payload,timestamp,provider,thought_ms,phase,stamped,row_class ON transcript
WHEN OLD.payload_id IS NOT NULL OR NEW.payload_id IS NULL BEGIN INSERT INTO transcript_rewrites(session,seq) VALUES(OLD.session,OLD.seq); INSERT INTO transcript_rewrites(session,seq) VALUES(NEW.session,NEW.seq); END;
