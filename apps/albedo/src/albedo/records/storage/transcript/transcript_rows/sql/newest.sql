-- albedo: columns seq:INTEGER, payload:BLOB
-- returns: PayloadRow
SELECT seq,CAST(body AS BLOB) AS payload! FROM transcript_contents
WHERE session=@session ORDER BY seq DESC LIMIT @limit;
