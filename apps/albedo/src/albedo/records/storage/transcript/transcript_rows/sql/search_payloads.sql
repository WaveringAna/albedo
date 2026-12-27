-- albedo: binds seqs:TEXT, bytes:INTEGER
SELECT session, seq, payload FROM transcript
WHERE seq IN (
  SELECT seq FROM (
    SELECT t.seq, length(t.payload) AS size,
           SUM(length(t.payload)) OVER (ORDER BY wanted.key) AS total
    FROM json_each(@seqs) wanted CROSS JOIN transcript t ON t.seq = wanted.value
  )
  WHERE total - size < @bytes
)
ORDER BY seq DESC;
