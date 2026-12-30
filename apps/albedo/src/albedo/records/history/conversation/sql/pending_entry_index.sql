-- albedo: columns seq:INTEGER, session:TEXT, payload:BLOB, calls_indexed:INTEGER, row_kind:TEXT?
-- albedo: binds limit:INTEGER
SELECT seq, session, CAST(body AS BLOB) AS payload!, calls_indexed, row_kind FROM transcript_contents WHERE calls_indexed=0 OR summary_indexed=0 ORDER BY seq LIMIT @limit
