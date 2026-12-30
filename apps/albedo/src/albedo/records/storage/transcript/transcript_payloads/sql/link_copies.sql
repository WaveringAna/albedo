-- albedo: binds original:INTEGER, copy:INTEGER
UPDATE transcript SET payload_id=@original, payload=X''
WHERE seq IN (@original,@copy) AND payload_id IS NULL
  AND payload=(SELECT payload FROM transcript_bodies WHERE id=@original)
RETURNING seq;
