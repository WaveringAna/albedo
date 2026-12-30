-- albedo: binds after:INTEGER
SELECT CAST(rowid AS INTEGER) AS row_id!, CAST(text AS BLOB) AS text!
FROM snapcompact_archive
WHERE rowid > (@after + 0) AND packed IS NULL
ORDER BY rowid LIMIT 16;
