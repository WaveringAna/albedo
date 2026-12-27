SELECT id AS id!, kind, deliver, created_at,
  CAST(CASE WHEN kind = 'event' THEN held_until END AS INTEGER) AS event_until?,
  CAST(COALESCE(length(payload), length(CAST(body AS BLOB))) AS INTEGER) AS bytes!,
  (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure?,
  (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail?, sender_name
FROM mail WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc

  AND id NOT IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
  AND (@include_letters = 'yes' OR kind NOT IN ('task', 'request', 'message', 'result', 'unreviewed', 'webhook', 'event', 'job'))
ORDER BY position, created_at, id;
