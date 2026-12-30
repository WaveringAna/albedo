-- albedo: binds after:INTEGER, limit:INTEGER, bytes:INTEGER
SELECT seq, payload FROM transcript
WHERE seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM (
      SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript
      WHERE seq > @after AND payload_id IS NULL AND typeof(payload) = 'blob'
         AND COALESCE(raw_bytes,length(payload)) >= 64
      ORDER BY seq LIMIT @limit
    )
  )
  WHERE through - size < @bytes
)
ORDER BY seq;
