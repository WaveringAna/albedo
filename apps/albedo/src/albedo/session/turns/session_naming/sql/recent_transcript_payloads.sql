SELECT payload AS payload! FROM transcript WHERE session=? AND length(payload)<=32768 ORDER BY seq DESC LIMIT 16
