-- albedo: binds checkpoint:INTEGER
-- The original sequence is an available key unless an earlier version still
-- belongs to another branch. A subsequent update checks the bytes either way.
INSERT OR IGNORE INTO transcript_bodies(id,payload)
SELECT seq,payload FROM transcript WHERE session=@source AND seq<=@checkpoint
  AND payload_id IS NULL AND raw_bytes IS NOT NULL AND length(payload)>=128;
