-- albedo: binds session:TEXT, after:INTEGER, cutoff:INTEGER, limit:INTEGER, bytes:INTEGER
-- albedo: columns seq:INTEGER, timestamp:INTEGER?, payload:BLOB?
SELECT seq, timestamp, CASE WHEN timestamp <= @cutoff THEN CAST(body AS BLOB) END AS payload FROM transcript_contents
WHERE seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM (
      SELECT seq, COALESCE(raw_bytes, length(body)) AS size FROM transcript_contents
      WHERE session = @session AND seq > @after AND row_class = 'other'
      ORDER BY seq LIMIT @limit
    )
  )
  WHERE through - size < @bytes
)
ORDER BY seq;
