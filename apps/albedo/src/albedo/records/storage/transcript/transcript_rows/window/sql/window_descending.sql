-- albedo: binds page_rows:INTEGER, cursor:INTEGER
-- returns: SearchWindowRow
SELECT CAST(page_last AS INTEGER) AS last!,
       CAST(hit_seq AS INTEGER) AS hit_seq?,
       CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload?,
       CAST(hit_raw_bytes AS INTEGER) AS hit_raw_bytes?
FROM (
  WITH page AS MATERIALIZED (
    -- one bound on the cursor's side: with two, sqlite walks every row between them
    SELECT seq FROM (
      SELECT seq, size, sum(size) OVER (ORDER BY seq DESC) AS through FROM (
        SELECT seq, COALESCE(raw_bytes, length(payload)) AS size FROM transcript
        WHERE session = @session AND seq >= @low AND seq < min(@cursor, @high + 1)
        ORDER BY seq DESC LIMIT @page_rows
      )
    ) WHERE through - size < 8388608
  ), hits AS (
    -- a compressed payload cannot be probed here, so the caller probes it
    SELECT seq, body AS payload, raw_bytes FROM transcript_contents
    WHERE seq IN page AND (raw_bytes IS NOT NULL OR instr(lower(payload), @probe) > 0)
  )
  SELECT (SELECT COALESCE(MIN(seq), -1) FROM page) AS page_last,
         hits.seq AS hit_seq, hits.payload AS hit_payload, hits.raw_bytes AS hit_raw_bytes
  FROM (SELECT 1) LEFT JOIN hits ON 1
)
ORDER BY hit_seq DESC;
