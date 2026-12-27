-- albedo: fragment
AND s.id NOT IN (SELECT value FROM json_each(?))
