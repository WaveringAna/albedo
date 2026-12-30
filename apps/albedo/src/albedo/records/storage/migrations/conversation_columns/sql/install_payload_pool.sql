-- albedo: script
CREATE INDEX IF NOT EXISTS transcript_body_refs ON transcript(payload_id) WHERE payload_id IS NOT NULL;
CREATE VIEW IF NOT EXISTS transcript_contents AS
SELECT t.*, CASE WHEN payload_id IS NULL THEN t.payload
                 ELSE (SELECT payload FROM transcript_bodies WHERE id=t.payload_id)
            END AS body
FROM transcript t;
CREATE TRIGGER IF NOT EXISTS transcript_body_delete AFTER DELETE ON transcript
WHEN OLD.payload_id IS NOT NULL BEGIN
  DELETE FROM transcript_bodies WHERE id=OLD.payload_id
    AND NOT EXISTS(SELECT 1 FROM transcript WHERE payload_id=OLD.payload_id);
END;
CREATE TRIGGER IF NOT EXISTS transcript_body_replace AFTER UPDATE OF payload_id ON transcript
WHEN OLD.payload_id IS NOT NULL AND OLD.payload_id IS NOT NEW.payload_id BEGIN
  DELETE FROM transcript_bodies WHERE id=OLD.payload_id
    AND NOT EXISTS(SELECT 1 FROM transcript WHERE payload_id=OLD.payload_id);
END;
