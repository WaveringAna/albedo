UPDATE mail SET key=@key
WHERE key IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
