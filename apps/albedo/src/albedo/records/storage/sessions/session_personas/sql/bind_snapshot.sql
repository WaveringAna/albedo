UPDATE sessions
SET persona_snapshot = :snapshot, persona_metadata = :metadata
WHERE id = :session;
