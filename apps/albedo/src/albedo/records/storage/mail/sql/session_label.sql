-- albedo: columns label:TEXT
SELECT COALESCE(NULLIF(f.name, ''), NULLIF(s.name, ''), s.title) AS label
FROM sessions s
LEFT JOIN session_family f ON f.session = s.id
WHERE s.id = @session
LIMIT 1;
