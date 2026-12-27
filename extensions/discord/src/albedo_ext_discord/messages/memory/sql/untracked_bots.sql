SELECT b.session FROM discord_bots b LEFT JOIN discord_memory_epochs e ON e.session=b.session WHERE e.session IS NULL
