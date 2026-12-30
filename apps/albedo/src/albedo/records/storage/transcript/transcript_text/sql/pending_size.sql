-- albedo: binds limit:INTEGER
SELECT COUNT(*) AS row_count, CAST(COALESCE(SUM(size),0) AS INTEGER) AS bytes!
FROM (
  SELECT COALESCE(t.raw_bytes,length(t.payload)) AS size
  FROM transcript_text_pending p JOIN transcript t ON t.seq = p.seq
  ORDER BY p.seq DESC LIMIT @limit
);
