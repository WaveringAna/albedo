-- albedo: binds limit:INTEGER
SELECT CAST(body AS BLOB) AS payload! FROM transcript_contents WHERE session=? AND turn_id=? ORDER BY seq DESC LIMIT @limit
