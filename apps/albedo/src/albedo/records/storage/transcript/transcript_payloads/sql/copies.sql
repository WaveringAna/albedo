-- albedo: binds after:INTEGER, limit:INTEGER, bytes:INTEGER
-- albedo: columns seq:INTEGER, original:INTEGER?
-- Forks preserve timestamps. Match bytes as well: several distinct rows
-- of the same size can be written in one turn.
SELECT t.seq, (
  SELECT COALESCE(s.payload_id, s.seq) FROM transcript_contents s
  WHERE s.timestamp=t.timestamp AND s.raw_bytes=t.raw_bytes AND s.seq<t.seq
    AND s.body=t.payload
  ORDER BY s.seq LIMIT 1
) AS original FROM transcript t WHERE t.seq IN (
  SELECT seq FROM (
    SELECT seq, size, SUM(size) OVER (ORDER BY seq) AS through FROM (
      SELECT seq, raw_bytes AS size FROM transcript
      WHERE seq>@after AND raw_bytes IS NOT NULL AND timestamp IS NOT NULL
        AND payload_id IS NULL AND length(payload)>=128
      ORDER BY seq LIMIT @limit
    )
  ) WHERE through - size < @bytes
) ORDER BY t.seq;
