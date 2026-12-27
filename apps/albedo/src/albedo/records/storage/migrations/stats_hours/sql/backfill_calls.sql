-- albedo: binds after:INTEGER, through:INTEGER
INSERT INTO stats_hours(hour_ms,kind,name,count)
SELECT t.timestamp/3600000*3600000, 'tool', c.name, COUNT(*)
FROM transcript_calls c
JOIN transcript t ON t.seq=c.seq
JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0)
WHERE c.rowid > @after AND c.rowid <= @through AND t.timestamp IS NOT NULL
GROUP BY 1, 3
ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count;
