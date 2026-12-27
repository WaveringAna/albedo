-- albedo: script
CREATE TABLE IF NOT EXISTS discord_memory_epochs (
  session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
  epoch TEXT NOT NULL
);
CREATE TRIGGER IF NOT EXISTS discord_memory_attached AFTER INSERT ON discord_bots
BEGIN
  INSERT OR IGNORE INTO discord_memory_epochs(session,epoch)
  VALUES(NEW.session,lower(hex(randomblob(16))));
END;
CREATE TRIGGER IF NOT EXISTS discord_memory_detached AFTER DELETE ON discord_bots
BEGIN
  UPDATE discord_memory_epochs SET epoch=lower(hex(randomblob(16))) WHERE session=OLD.session;
END;
CREATE TRIGGER IF NOT EXISTS discord_memory_token_changed
AFTER UPDATE OF token ON discord_bots WHEN OLD.token<>NEW.token
BEGIN
  UPDATE discord_memory_epochs SET epoch=lower(hex(randomblob(16))) WHERE session=NEW.session;
END;
CREATE TABLE IF NOT EXISTS discord_memory_routes (
  session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
  bot TEXT NOT NULL, bot_user TEXT NOT NULL, recall INTEGER NOT NULL,
  channel TEXT NOT NULL, message TEXT NOT NULL, author TEXT NOT NULL,
  parent TEXT, dm INTEGER NOT NULL, mentioned INTEGER NOT NULL, epoch TEXT NOT NULL,
  PRIMARY KEY(bot,channel,message)
);
CREATE INDEX IF NOT EXISTS discord_memory_recalled ON discord_memory_routes(channel,message,bot_user) WHERE recall=1;
CREATE INDEX IF NOT EXISTS discord_memory_routes_session ON discord_memory_routes(session);
