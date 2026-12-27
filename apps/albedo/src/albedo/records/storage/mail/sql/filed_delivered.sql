-- returns: StatusRow
SELECT id AS id!, recipient AS recipient!, created_at, delivered_at, dropped_at, attempts AS attempts!, last_error
FROM mail
WHERE key = @key AND key IS NOT NULL AND delivered_at IS NOT NULL AND id > @after
ORDER BY id LIMIT @limit;
