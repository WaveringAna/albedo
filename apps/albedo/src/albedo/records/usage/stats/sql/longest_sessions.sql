-- returns: SessionRow
-- albedo: columns id:TEXT, title:TEXT, created_at:INTEGER?, rows:INTEGER
SELECT id, title, created_at, COALESCE(transcript_count, 0) AS rows
FROM sessions
WHERE created_at >= @since AND created_at < @until AND stage <> 'importing'
ORDER BY 4 DESC, 1
LIMIT @page_size;
