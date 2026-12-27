-- returns: StatusRow
SELECT id AS id!, recipient AS recipient!, created_at, delivered_at, dropped_at, attempts AS attempts!, last_error
FROM mail
WHERE id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
