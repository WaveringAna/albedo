SELECT 1 AS found FROM discord_memory_routes
WHERE channel=@channel AND message=@source AND recall=1 AND bot_user=@author LIMIT 1
