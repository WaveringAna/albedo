-- albedo: script
CREATE INDEX IF NOT EXISTS cells_output ON cells(output_seq) WHERE output_seq IS NOT NULL;
CREATE TRIGGER IF NOT EXISTS cells_keep_deleted_output BEFORE DELETE ON transcript
BEGIN
  UPDATE cells SET output_copy=(SELECT body FROM transcript_contents WHERE seq=OLD.seq),
                   output_seq=NULL
  WHERE output_seq=OLD.seq AND session=OLD.session;
END;
CREATE TRIGGER IF NOT EXISTS cells_keep_replaced_output BEFORE UPDATE OF payload ON transcript
WHEN NEW.payload_id IS NULL AND (OLD.payload_id IS NOT NULL OR OLD.payload IS NOT NEW.payload)
BEGIN
  UPDATE cells SET output_copy=(SELECT body FROM transcript_contents WHERE seq=OLD.seq),
                   output_seq=NULL
  WHERE output_seq=OLD.seq AND session=OLD.session;
END;
