SELECT b.token,b.token_ref,b.owner_id,r.author,r.parent,r.dm,r.mentioned,r.recall FROM discord_memory_routes r
JOIN discord_bots b ON b.id=r.bot LEFT JOIN discord_memory_epochs e ON e.session=b.session
WHERE r.bot=@bot AND r.channel=@channel AND r.message=@message AND b.session=@session
AND b.enabled=1 AND r.session=b.session AND r.epoch=COALESCE(e.epoch,'')
