-- albedo: binds payload:BLOB, raw_bytes:INTEGER?, seq:INTEGER, session:TEXT, expected:BLOB
UPDATE transcript SET payload_id = NULL, payload = @payload, raw_bytes = @raw_bytes
WHERE seq = @seq AND session = @session
  AND (SELECT CAST(body AS BLOB) FROM transcript_contents WHERE seq = @seq) = @expected
RETURNING seq AS seq!;
