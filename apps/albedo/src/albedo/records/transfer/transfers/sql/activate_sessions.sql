UPDATE sessions
SET stage = @idle_stage,
    activity_seq = (SELECT COALESCE(MAX(activity_seq), 0) + 1 FROM sessions),
    transcript_count = (SELECT COUNT(*) FROM transcript WHERE session = sessions.id)
WHERE id IN (SELECT value FROM json_each(@sessions_json)) AND stage = @importing_stage;
