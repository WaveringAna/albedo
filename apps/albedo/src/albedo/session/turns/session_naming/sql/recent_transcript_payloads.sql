SELECT CAST(body AS BLOB) AS payload! FROM transcript_contents WHERE session=? AND COALESCE(raw_bytes,length(payload))<=32768 ORDER BY seq DESC LIMIT 16
