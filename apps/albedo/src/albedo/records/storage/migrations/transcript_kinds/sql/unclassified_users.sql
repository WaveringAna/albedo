-- albedo: columns seq:INTEGER, payload:BLOB
SELECT seq,CAST(body AS BLOB) AS payload! FROM transcript_contents
WHERE row_class='user' AND row_kind IS NULL ORDER BY seq LIMIT 128;
