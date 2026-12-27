-- albedo: binds session:TEXT
INSERT INTO discord_memory_epochs(session,epoch) VALUES(@session,lower(hex(randomblob(16))))
ON CONFLICT(session) DO UPDATE SET epoch=excluded.epoch
