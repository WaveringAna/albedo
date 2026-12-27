-- returns: WaitingRow
SELECT id AS id!, recipient AS recipient!,
  COALESCE(sender, (SELECT r.sender FROM mail_remote r WHERE r.letter = mail.id)) AS sender?,
  sender_name, kind, body, created_at AS created_at!,
  (SELECT s.reason FROM mail_stops s WHERE s.letter = mail.id) AS failure?,
  (SELECT s.detail FROM mail_stops s WHERE s.letter = mail.id) AS detail?,
  display, payload, deliver, position, attempts, last_error
FROM mail WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc

  AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)))
ORDER BY position, created_at, id;
