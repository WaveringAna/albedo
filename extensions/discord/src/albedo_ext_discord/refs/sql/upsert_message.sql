INSERT INTO discord_message_refs(bot,channel_id,number,message_id,author_id,author_name,excerpt)
VALUES(@bot,@channel,(SELECT coalesce(max(number),0)+1 FROM discord_message_refs WHERE bot=@bot AND channel_id=@channel),@message,@author_id,@author,@excerpt)
ON CONFLICT(bot,channel_id,message_id) DO UPDATE SET
  author_id=coalesce(excluded.author_id,author_id),
  author_name=coalesce(excluded.author_name,author_name),
  excerpt=CASE WHEN deleted=0 THEN coalesce(excluded.excerpt,excerpt) END
RETURNING number,author_id,author_name,excerpt
