SELECT p.session, p.sender FROM (
  SELECT m.recipient AS session, m.sender, MAX(m.delivered_at) AS asked
  FROM mail m
  WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NOT NULL
    AND m.delivered_at IS NOT NULL AND m.kind IN ('task', 'request')
  GROUP BY m.recipient, m.sender
) p
WHERE NOT EXISTS (
  SELECT 1 FROM mail r
  WHERE r.recipient = p.sender AND r.sender = p.session AND r.created_at >= p.asked
)
