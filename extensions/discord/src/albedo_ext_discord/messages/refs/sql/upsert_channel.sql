-- albedo: binds guild:TEXT?, name:TEXT?, observed:INTEGER
INSERT INTO discord_channel_refs(bot,channel_id,ref,guild_name,channel_name)
VALUES(@bot,@channel,(SELECT coalesce(max(ref),0)+1 FROM discord_channel_refs WHERE bot=@bot),@guild,@name)
ON CONFLICT(bot,channel_id) DO UPDATE SET
  guild_name=CASE WHEN @observed=1 THEN coalesce(excluded.guild_name,guild_name)
    ELSE coalesce(guild_name,excluded.guild_name) END,
  channel_name=CASE WHEN @observed=1 THEN coalesce(excluded.channel_name,channel_name)
    ELSE coalesce(channel_name,excluded.channel_name) END
RETURNING ref,channel_name,guild_name
