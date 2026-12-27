-- returns: DispatchRow
SELECT
  recipient AS recipient!,
  CAST(COUNT(*) AS INTEGER) AS count!,
  CAST(CASE WHEN typeof(MIN(created_at)) = 'integer'
            THEN MIN(created_at) ELSE 0 END AS INTEGER) AS oldest!
FROM mail
WHERE
-- albedo: include waiting.sql.inc
AND deliver IN ('steer', 'wait', 'alone')
  AND recipient NOT IN (SELECT id FROM sessions WHERE stage = 'importing')
  AND NOT (kind IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job') AND (
    EXISTS (
      SELECT 1 FROM session_family WHERE session_family.session = mail.recipient
        AND session_family.closed_at IS NOT NULL
    )
    OR EXISTS (
      SELECT 1 FROM sessions WHERE sessions.id = mail.recipient
        AND sessions.peer_closed_at IS NOT NULL
    )
  ))
GROUP BY recipient ORDER BY MIN(created_at);
