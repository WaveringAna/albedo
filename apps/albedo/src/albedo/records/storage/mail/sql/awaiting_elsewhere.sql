-- returns: RemoteRequestRow
-- albedo: binds session:TEXT
-- albedo: columns id:TEXT, session:TEXT, preview:TEXT, created_at:INTEGER, name:TEXT
WITH selected(id) AS (VALUES (@session)), awaiting AS (
-- albedo: include mesh_awaiting.sql.inc
)
SELECT a.id, a.recipient AS session, substr(o.body, 1, 512) AS preview,
  a.created_at, substr(a.recipient, 66) AS name
FROM awaiting a JOIN mail_outbox o ON o.id = a.id
UNION ALL
SELECT o.id, o.recipient, CAST(substr(o.body, 1, 512) AS TEXT) AS preview,
  o.created_at, COALESCE(f.name, o.recipient) AS name
FROM mail_outbox o LEFT JOIN family_remote f ON f.session = o.sender AND f.member = o.recipient
WHERE o.sender = @session AND o.direction = 'pull' AND o.kind = 'request' AND o.bounced_at IS NULL
  AND o.created_at = (SELECT MAX(created_at) FROM mail_outbox
    WHERE sender = @session AND recipient = o.recipient AND kind = 'request')
  AND NOT EXISTS (SELECT 1 FROM mail m JOIN mail_remote r ON r.letter = m.id
    WHERE m.recipient = @session AND r.sender = o.recipient AND m.created_at >= o.created_at);
