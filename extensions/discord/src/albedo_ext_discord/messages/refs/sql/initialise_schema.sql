-- albedo: script
CREATE TABLE IF NOT EXISTS discord_channel_refs (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 channel_id TEXT NOT NULL,
 ref INTEGER NOT NULL,
 guild_name TEXT,
 channel_name TEXT,
 PRIMARY KEY(bot,channel_id),
 UNIQUE(bot,ref)
);
CREATE TABLE IF NOT EXISTS discord_message_refs (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 channel_id TEXT NOT NULL,
 number INTEGER NOT NULL,
 message_id TEXT NOT NULL,
 author_id TEXT,
 author_name TEXT,
 excerpt TEXT,
 deleted INTEGER NOT NULL DEFAULT 0 CHECK(deleted IN (0,1)),
 PRIMARY KEY(bot,channel_id,number),
 UNIQUE(bot,channel_id,message_id)
);
