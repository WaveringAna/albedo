UPDATE discord_message_refs SET deleted=1,excerpt=NULL WHERE bot=@bot AND channel_id=@channel AND message_id=@message
