-- albedo: binds after:INTEGER, through:INTEGER
INSERT INTO stats_hours(hour_ms,kind,name,count)
SELECT created/3600000*3600000, 'session', cwd, COUNT(*) FROM (
  SELECT s.cwd, COALESCE(s.created_at, s.activity_at,
    (SELECT t.timestamp FROM transcript t WHERE t.session=s.id AND t.timestamp IS NOT NULL ORDER BY t.seq LIMIT 1)) AS created
  FROM sessions s
  WHERE s.rowid > @after AND s.rowid <= @through AND s.stage<>'importing'
)
WHERE created IS NOT NULL
GROUP BY 1, 3
ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count;
