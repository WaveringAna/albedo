-- albedo: binds after:INTEGER
SELECT CAST(rowid AS INTEGER) AS row_id!, CAST(data AS BLOB) AS data!
FROM snapcompact_frames
WHERE rowid > (@after + 0) AND png IS NULL
ORDER BY rowid LIMIT 16;
