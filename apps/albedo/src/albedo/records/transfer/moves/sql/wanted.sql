SELECT id AS id!, COALESCE(provider,'') AS provider!, model AS model! FROM sessions WHERE id IN (SELECT value FROM json_each(?))
