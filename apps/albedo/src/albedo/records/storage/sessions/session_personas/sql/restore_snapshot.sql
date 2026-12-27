UPDATE sessions
SET persona_snapshot = :snapshot, persona_metadata = :metadata, config_revision = config_revision + :increment
WHERE id = :session;
