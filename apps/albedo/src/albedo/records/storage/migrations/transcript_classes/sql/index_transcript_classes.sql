-- albedo: script
CREATE INDEX IF NOT EXISTS transcript_pending_class ON transcript(seq) WHERE row_class IS NULL; CREATE INDEX IF NOT EXISTS transcript_users ON transcript(session,seq) WHERE row_class IN ('user','image_fit'); CREATE INDEX IF NOT EXISTS transcript_fits ON transcript(session,seq) WHERE row_class='image_fit'
