-- albedo: binds seq:INTEGER
INSERT INTO ask_sessions(session, profile, model, low, high)
VALUES(@session, @profile, @model, @seq, @seq)
ON CONFLICT(session) DO NOTHING
