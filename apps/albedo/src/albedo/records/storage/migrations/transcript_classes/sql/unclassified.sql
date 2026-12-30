-- albedo: columns seq:INTEGER, payload:BLOB, session:TEXT
SELECT seq,CAST(body AS BLOB) AS payload!,session FROM transcript_contents
WHERE row_class IS NULL ORDER BY seq LIMIT 128;
