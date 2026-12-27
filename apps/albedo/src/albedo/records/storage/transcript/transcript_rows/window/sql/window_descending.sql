-- albedo: binds page_rows:INTEGER, cursor:INTEGER
-- returns: SearchWindowRow
SELECT CAST(page_last AS INTEGER) AS last!,
       CAST(hit_seq AS INTEGER) AS hit_seq?,
       CAST(CASE WHEN typeof(hit_payload) IN ('blob', 'text') THEN hit_payload END AS BLOB) AS hit_payload?
FROM (
  WITH page AS MATERIALIZED (
    -- one bound on the cursor's side: with two, sqlite walks every row between them
    SELECT seq FROM transcript
    WHERE session = @session AND seq >= @low AND seq < min(@cursor, @high + 1)
    ORDER BY seq DESC LIMIT @page_rows
  ), hits AS (
    SELECT seq, payload FROM transcript
    WHERE seq IN page AND instr(lower(payload), @probe) > 0
  )
  SELECT (SELECT COALESCE(MIN(seq), -1) FROM page) AS page_last,
         hits.seq AS hit_seq, hits.payload AS hit_payload
  FROM (SELECT 1) LEFT JOIN hits ON 1
)
ORDER BY hit_seq DESC;
