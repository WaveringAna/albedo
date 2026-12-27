-- albedo: fragment
AND s.id IN (SELECT value FROM json_each(?))
