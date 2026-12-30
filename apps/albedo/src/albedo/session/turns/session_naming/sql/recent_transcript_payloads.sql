SELECT payload AS payload! FROM transcript WHERE session=? AND COALESCE(raw_bytes,length(payload))<=32768 ORDER BY seq DESC LIMIT 16
