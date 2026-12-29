SELECT session, recipient, id, created_at FROM (
  SELECT o.sender AS session, o.recipient, o.peer, o.id, o.created_at, o.bounced_at,
    ROW_NUMBER() OVER (
      PARTITION BY o.sender, o.recipient ORDER BY o.created_at DESC, o.id DESC
    ) AS latest
  FROM mail_outbox o
  WHERE o.sender IN (SELECT id FROM selected) AND o.kind = 'request'
    AND o.direction = 'push' AND substr(o.recipient, 65, 1) = '~'
    AND o.peer = 'iroh://' || substr(o.recipient, 1, 64) || '/'
) q
WHERE latest = 1 AND bounced_at IS NULL AND NOT EXISTS (
  SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id
  WHERE m.recipient = q.session AND m.sender IS NULL AND r.sender = q.recipient
    AND r.peer = q.peer AND m.created_at >= q.created_at
)
