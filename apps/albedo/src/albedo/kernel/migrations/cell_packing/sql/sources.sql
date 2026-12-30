-- albedo: binds after:INTEGER
-- albedo: columns position:INTEGER, source:TEXT
SELECT CAST(rowid AS INTEGER) AS position!, source FROM cells
WHERE rowid > (@after + 0) AND source_frame IS NULL AND octet_length(source)>=512
ORDER BY rowid LIMIT 32
