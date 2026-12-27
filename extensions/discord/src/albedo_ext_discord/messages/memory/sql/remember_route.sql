-- albedo: binds dm:INTEGER, mentioned:INTEGER, parent:TEXT?, recall:INTEGER
INSERT INTO discord_memory_routes(session,bot,bot_user,recall,channel,message,author,parent,dm,mentioned,epoch)
SELECT b.session,b.id,COALESCE(b.user_id,b.application_id,''),@recall,@channel,@message,@author,@parent,@dm,@mentioned,COALESCE(e.epoch,'')
FROM discord_bots b LEFT JOIN discord_memory_epochs e ON e.session=b.session
WHERE b.id=@bot AND b.enabled=1
ON CONFLICT(bot,channel,message) DO NOTHING RETURNING message
