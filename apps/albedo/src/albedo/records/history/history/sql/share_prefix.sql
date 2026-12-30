-- albedo: binds checkpoint:INTEGER
UPDATE transcript SET payload_id=seq, payload=X''
WHERE session=@source AND seq<=@checkpoint AND payload_id IS NULL
  AND raw_bytes IS NOT NULL AND length(payload)>=128
  AND EXISTS(SELECT 1 FROM transcript_bodies b WHERE b.id=transcript.seq AND b.payload=transcript.payload);
