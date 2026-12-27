-- albedo: script
CREATE INDEX IF NOT EXISTS transcript_pending_kind ON transcript(seq) WHERE row_class='user' AND row_kind IS NULL
