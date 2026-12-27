INSERT OR IGNORE INTO discord_memory_epochs(session,epoch) VALUES(@session,lower(hex(randomblob(16))))
