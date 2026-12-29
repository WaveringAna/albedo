-- returns: CrossedRow
-- albedo: binds recipient:TEXT, sender:TEXT
-- albedo: columns req_created:INTEGER?, req_delivered:INTEGER?, reply_created:INTEGER?, reply_delivered:INTEGER?
WITH requests AS (
  SELECT id, created_at, delivered_at FROM mail
  WHERE recipient = @recipient AND sender = @sender
    AND kind = 'request' AND delivered_at IS NOT NULL
  UNION ALL
  SELECT m.id, m.created_at, m.delivered_at FROM mail m JOIN mail_remote r ON r.letter = m.id
  WHERE m.recipient = @recipient AND m.sender IS NULL AND r.sender = @sender
    AND m.kind = 'request' AND m.delivered_at IS NOT NULL
    AND substr(@sender, 65, 1) = '~'
    AND r.peer = 'iroh://' || substr(@sender, 1, 64) || '/'
), replies AS (
  SELECT id, created_at, delivered_at FROM mail
  WHERE recipient = @sender AND sender = @recipient
    AND kind IN ('task', 'request', 'message', 'result') AND dropped_at IS NULL
  UNION ALL
  SELECT id, created_at, delivered_at FROM mail_outbox
  WHERE recipient = @sender AND sender = @recipient
    AND kind IN ('task', 'request', 'message', 'result') AND bounced_at IS NULL
    AND direction = 'push' AND substr(@sender, 65, 1) = '~'
    AND peer = 'iroh://' || substr(@sender, 1, 64) || '/'
), request AS (
  SELECT * FROM requests ORDER BY delivered_at DESC, created_at DESC, id DESC LIMIT 1
), reply AS (
  SELECT * FROM replies ORDER BY created_at DESC, id DESC LIMIT 1
)
SELECT request.created_at AS req_created, request.delivered_at AS req_delivered,
  reply.created_at AS reply_created, reply.delivered_at AS reply_delivered
FROM (SELECT 1) LEFT JOIN request ON TRUE LEFT JOIN reply ON TRUE;
