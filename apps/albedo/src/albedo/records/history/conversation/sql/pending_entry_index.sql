-- albedo: binds limit:INTEGER
SELECT seq, session, payload, calls_indexed, row_kind FROM transcript WHERE calls_indexed=0 OR summary_indexed=0 ORDER BY seq LIMIT @limit
