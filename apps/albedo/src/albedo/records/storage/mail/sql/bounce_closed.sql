-- returns: BouncedRow
-- albedo: columns id:TEXT, sender:TEXT?, kind:TEXT, preview:TEXT
UPDATE mail
SET dropped_at = @now,
    payload = NULL,
    held_until = NULL,
    last_error = 'recipient closed'
WHERE recipient = @recipient
  AND delivered_at IS NULL
  AND dropped_at IS NULL
  AND kind IN ('message', 'task', 'request')
RETURNING id, sender, kind, CAST(substr(body, 1, 200) AS TEXT) AS preview;
