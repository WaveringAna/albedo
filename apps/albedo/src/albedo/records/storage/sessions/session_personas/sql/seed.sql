INSERT INTO session_personas(session,seq,snapshot,metadata)
SELECT id,0,persona_snapshot,persona_metadata FROM sessions
WHERE id = :session AND NOT EXISTS(SELECT 1 FROM session_personas WHERE session = :session);
