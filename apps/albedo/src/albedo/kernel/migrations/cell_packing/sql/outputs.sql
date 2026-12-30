-- albedo: binds after:INTEGER
-- albedo: columns seq:INTEGER, session:TEXT, payload:BLOB
SELECT seq, session, CAST(body AS BLOB) AS payload FROM transcript_contents
WHERE seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM (
      SELECT seq, COALESCE(raw_bytes,length(payload)) AS size FROM transcript
      WHERE seq>@after AND row_class='other' AND COALESCE(raw_bytes,length(payload))>=512
      ORDER BY seq LIMIT 128
    )
  ) WHERE through - size < 2097152
) ORDER BY seq
