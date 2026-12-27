SELECT payload AS payload! FROM submission_events WHERE session=? AND length(payload)<=65536 ORDER BY seq DESC LIMIT 8
