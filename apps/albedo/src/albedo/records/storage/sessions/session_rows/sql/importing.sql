SELECT id AS id! FROM sessions
WHERE stage = 'importing' AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
