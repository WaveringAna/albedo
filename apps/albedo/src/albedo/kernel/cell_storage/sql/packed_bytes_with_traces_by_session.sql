-- returns: CellBytesRow
-- albedo: columns session:TEXT?, bytes:INTEGER
SELECT c.session,
       COALESCE(SUM(COALESCE(LENGTH(c.source_frame), octet_length(c.source))
         + COALESCE(LENGTH(c.payload), 0) + COALESCE(LENGTH(c.output_hash), 0)
         + COALESCE(LENGTH(c.output_copy), 0)
         + COALESCE(LENGTH(t.payload), 0)), 0) AS bytes
FROM cells c
LEFT JOIN cell_traces t ON t.id = c.id
GROUP BY c.session;
