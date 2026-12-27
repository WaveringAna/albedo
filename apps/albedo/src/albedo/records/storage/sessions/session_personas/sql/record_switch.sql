INSERT INTO session_personas(session,seq,snapshot,metadata)
SELECT id,(SELECT MAX(seq) FROM transcript WHERE session = :session),persona_snapshot,persona_metadata
FROM sessions WHERE id = :session;
