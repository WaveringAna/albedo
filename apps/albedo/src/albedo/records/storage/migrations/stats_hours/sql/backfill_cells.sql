-- albedo: binds after:INTEGER, through:INTEGER
INSERT INTO stats_hours(hour_ms,kind,name,count)
SELECT unixepoch(c.created_at)/3600*3600000, 'cell', '', COUNT(*)
FROM cells c
WHERE c.rowid > @after AND c.rowid <= @through AND unixepoch(c.created_at) IS NOT NULL
  AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.id=c.session AND s.stage='importing')
GROUP BY 1
ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count;
