-- albedo: binds after:INTEGER, through:INTEGER
INSERT INTO stats_hours(hour_ms,kind,name,count)
SELECT hour_ms, kind, name, SUM(count) FROM (
  SELECT i.started_at/3600000*3600000 AS hour_ms, 'turn' AS kind, '' AS name, 1 AS count
  FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing'
  WHERE i.rowid > @after AND i.rowid <= @through
  UNION ALL
  SELECT i.started_at/3600000*3600000, 'ended', i.state, 1
  FROM input_turns i JOIN sessions s ON s.id=i.session AND s.stage<>'importing'
  WHERE i.rowid > @after AND i.rowid <= @through AND i.state<>'running'
)
GROUP BY 1, 2, 3
ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count;
