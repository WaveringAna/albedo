SELECT DISTINCT recipient FROM mail
WHERE key IS NULL AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
