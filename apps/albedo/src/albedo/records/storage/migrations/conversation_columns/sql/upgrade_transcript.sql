-- albedo: add-columns
ALTER TABLE transcript ADD COLUMN timestamp INTEGER;
ALTER TABLE transcript ADD COLUMN provider TEXT;
ALTER TABLE transcript ADD COLUMN thought_ms INTEGER;
ALTER TABLE transcript ADD COLUMN phase TEXT CHECK(phase IN ('commentary','final'));
ALTER TABLE transcript ADD COLUMN turn_id TEXT;
ALTER TABLE transcript ADD COLUMN calls_indexed INTEGER NOT NULL DEFAULT 0 CHECK(calls_indexed IN (0,1));
ALTER TABLE transcript ADD COLUMN row_class TEXT CHECK(row_class IN ('user','image_fit','other'));
ALTER TABLE transcript ADD COLUMN stamped INTEGER NOT NULL DEFAULT 0 CHECK(stamped IN (0,1));
ALTER TABLE transcript ADD COLUMN row_kind TEXT;
ALTER TABLE transcript ADD COLUMN raw_bytes INTEGER;
ALTER TABLE transcript ADD COLUMN payload_id INTEGER REFERENCES transcript_bodies(id) CHECK(payload_id IS NULL OR payload=X'');
