-- returns: RecordedRow
SELECT author_id,deleted FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel AND message_id=@message
