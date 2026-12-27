-- returns: CrossedRow
-- albedo: binds recipient:TEXT, sender:TEXT
-- albedo: columns req_created:INTEGER?, req_delivered:INTEGER?, reply_created:INTEGER?, reply_delivered:INTEGER?
WITH request AS (
  SELECT created_at, delivered_at FROM mail
  WHERE recipient = @recipient AND sender = @sender
    AND kind = 'request' AND delivered_at IS NOT NULL
  ORDER BY delivered_at DESC, created_at DESC, id DESC LIMIT 1
), reply AS (
  SELECT created_at, delivered_at FROM mail
  WHERE recipient = @sender AND sender = @recipient
    AND kind IN ('task', 'request', 'message', 'result') AND dropped_at IS NULL
  ORDER BY created_at DESC, id DESC LIMIT 1
)
SELECT request.created_at AS req_created, request.delivered_at AS req_delivered,
  reply.created_at AS reply_created, reply.delivered_at AS reply_delivered
FROM (SELECT 1) LEFT JOIN request ON TRUE LEFT JOIN reply ON TRUE;
