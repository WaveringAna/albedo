SELECT session, sender, id, delivered_at FROM (
  SELECT m.recipient AS session, r.sender, r.peer, m.id, m.delivered_at,
    ROW_NUMBER() OVER (
      PARTITION BY m.recipient, r.sender
      ORDER BY m.delivered_at DESC, m.created_at DESC, m.id DESC
    ) AS latest
  FROM mail m JOIN mail_remote r ON r.letter = m.id
  WHERE m.recipient IN (SELECT id FROM selected) AND m.sender IS NULL
    AND m.kind = 'request' AND m.delivered_at IS NOT NULL
    AND substr(r.sender, 65, 1) = '~'
    AND r.peer = 'iroh://' || substr(r.sender, 1, 64) || '/'
) q
WHERE latest = 1 AND NOT EXISTS (
  SELECT 1 FROM mail_outbox o
  WHERE o.sender = q.session AND o.recipient = q.sender AND o.created_at >= q.delivered_at
    AND o.direction = 'push' AND o.peer = q.peer
)
