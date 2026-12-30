-- albedo: binds through:INTEGER, pending_from:INTEGER, session:TEXT
INSERT INTO replay_expiry(session, through, pending_from)
SELECT id, @through, @pending_from FROM sessions WHERE id = @session
ON CONFLICT(session) DO UPDATE SET through = excluded.through, pending_from = excluded.pending_from;
