-- albedo: add-columns
ALTER TABLE continuation_markers ADD COLUMN timestamp INTEGER;
ALTER TABLE continuation_markers ADD COLUMN turn_id TEXT;
