-- albedo: script
CREATE INDEX IF NOT EXISTS cells_output ON cells(output_seq) WHERE output_seq IS NOT NULL;
CREATE TRIGGER IF NOT EXISTS cells_keep_deleted_output BEFORE DELETE ON transcript
BEGIN
  UPDATE cells SET output_copy=OLD.payload, output_seq=NULL
  WHERE output_seq=OLD.seq AND session=OLD.session;
END;
CREATE TRIGGER IF NOT EXISTS cells_keep_replaced_output BEFORE UPDATE OF payload ON transcript
WHEN OLD.payload IS NOT NEW.payload
BEGIN
  UPDATE cells SET output_copy=OLD.payload, output_seq=NULL
  WHERE output_seq=OLD.seq AND session=OLD.session;
END;
