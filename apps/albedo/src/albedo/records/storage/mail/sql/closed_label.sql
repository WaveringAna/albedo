-- albedo: columns label:TEXT
SELECT COALESCE(NULLIF(f.name, ''), NULLIF(s.name, ''), s.title) AS label
FROM sessions s
LEFT JOIN session_family f ON f.session = s.id
WHERE s.id = @session
  AND (f.closed_at IS NOT NULL OR s.peer_closed_at IS NOT NULL)
LIMIT 1;
