SELECT (SELECT id FROM discord_bots WHERE session=@session) AS bot,
       (SELECT epoch FROM discord_memory_epochs WHERE session=@session) AS epoch
