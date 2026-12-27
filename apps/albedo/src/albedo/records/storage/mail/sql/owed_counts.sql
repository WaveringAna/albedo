-- returns: SessionCountRow
-- albedo: binds ids:TEXT
WITH pairs AS (
  SELECT
    m.recipient AS session,
    m.sender AS sender,
    MAX(m.delivered_at) AS asked
  FROM mail m
  WHERE m.recipient IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
    AND m.sender IS NOT NULL
    AND m.delivered_at IS NOT NULL
    AND m.kind IN ('task', 'request')
  GROUP BY m.recipient, m.sender
)
SELECT
  p.session AS session!,
  CAST(COUNT(*) AS INTEGER) AS count!
FROM pairs p
WHERE p.asked IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM mail r
    WHERE r.recipient = p.sender AND r.sender = p.session AND r.created_at >= p.asked
  )
GROUP BY p.session;
