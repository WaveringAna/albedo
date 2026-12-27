-- returns: SpanRow
-- albedo: binds after:INTEGER, watermark:INTEGER, limit:INTEGER
-- albedo: columns through:INTEGER?, rows:INTEGER
SELECT MAX(id), COUNT(*) FROM (
  SELECT seq AS id FROM transcript WHERE seq > @after AND seq <= @watermark ORDER BY seq LIMIT @limit
);
