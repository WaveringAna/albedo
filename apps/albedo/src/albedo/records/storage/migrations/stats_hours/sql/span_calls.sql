-- returns: SpanRow
-- albedo: binds after:INTEGER, watermark:INTEGER, limit:INTEGER
-- albedo: columns through:INTEGER?, rows:INTEGER
SELECT MAX(id), COUNT(*) FROM (
  SELECT rowid AS id FROM transcript_calls WHERE rowid > @after AND rowid <= @watermark ORDER BY rowid LIMIT @limit
);
