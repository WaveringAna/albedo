-- albedo: columns session:TEXT, seq:INTEGER, payload:BLOB
-- albedo: binds seqs:TEXT, bytes:INTEGER
SELECT session, seq, CAST(body AS BLOB) AS payload! FROM transcript_contents
WHERE seq IN (
  SELECT seq FROM (
    SELECT t.seq, COALESCE(t.raw_bytes, length(t.payload)) AS size,
           SUM(COALESCE(t.raw_bytes, length(t.payload))) OVER (ORDER BY wanted.key) AS total
    FROM json_each(@seqs) wanted CROSS JOIN transcript t ON t.seq = wanted.value
  )
  WHERE total - size < @bytes
)
ORDER BY seq DESC;
