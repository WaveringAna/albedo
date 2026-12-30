SELECT CAST(1 AS INTEGER) AS closed FROM sessions s
LEFT JOIN session_family f ON f.session = s.id
WHERE s.id = @recipient
  AND (f.closed_at IS NOT NULL OR f.handoff_pending = 1 OR s.peer_closed_at IS NOT NULL)
  AND EXISTS (
    SELECT 1 FROM mail
    WHERE recipient = @recipient
      AND kind IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job')
      AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
  );
