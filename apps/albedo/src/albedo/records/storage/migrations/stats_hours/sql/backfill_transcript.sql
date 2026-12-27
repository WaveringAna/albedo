-- albedo: binds after:INTEGER, through:INTEGER
INSERT INTO stats_hours(hour_ms,kind,name,count)
SELECT hour_ms, kind, '', SUM(count) FROM (
  SELECT t.timestamp/3600000*3600000 AS hour_ms,
         CASE WHEN t.row_class<>'user' THEN 'thought' WHEN NOT json_valid(t.row_kind) OR EXISTS(SELECT 1 FROM session_family f WHERE f.session=t.session) THEN NULL WHEN json_extract(t.row_kind,'$.kind')='said' AND json_extract(t.row_kind,'$.shown') IS NULL THEN 'typed' WHEN json_extract(t.row_kind,'$.kind')='note' AND json_extract(t.row_kind,'$.origin')='note' AND substr(json_extract(t.row_kind,'$.body'),1,36)='The user stopped this response here.' THEN 'stop' END AS kind,
         CASE WHEN t.row_class='user' THEN 1 ELSE t.thought_ms END AS count
  FROM transcript t JOIN sessions s ON s.id=t.session AND s.stage<>'importing' AND t.timestamp>=COALESCE(s.created_at,0)
  WHERE t.seq > @after AND t.seq <= @through AND t.timestamp IS NOT NULL AND (t.row_class='user' AND t.row_kind IS NOT NULL OR t.thought_ms>0)
)
WHERE kind IS NOT NULL
GROUP BY 1, 2
ON CONFLICT(hour_ms,kind,name) DO UPDATE SET count=count+excluded.count;
