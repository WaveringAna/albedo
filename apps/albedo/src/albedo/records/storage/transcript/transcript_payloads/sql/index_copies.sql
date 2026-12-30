-- albedo: script
CREATE INDEX IF NOT EXISTS transcript_copy_candidates ON transcript(timestamp,raw_bytes)
WHERE raw_bytes IS NOT NULL;
