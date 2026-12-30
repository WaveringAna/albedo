-- albedo: binds limit:INTEGER, bytes:INTEGER
SELECT seq, payload FROM transcript
WHERE seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq DESC) AS through FROM (
      SELECT p.seq, COALESCE(t.raw_bytes,length(t.payload)) AS size
      FROM transcript_text_pending p JOIN transcript t ON t.seq = p.seq
      ORDER BY p.seq DESC LIMIT @limit
    )
  )
  WHERE through - size < @bytes
)
ORDER BY seq DESC;
