-- albedo: script
-- albedo: requires table temp.mail_kept
INSERT INTO mail(
  id, recipient, sender, sender_name, kind, body, created_at, delivered_at,
  delivery_owner, attempts, last_error, position, display, payload, dropped_at,
  deliver, key, held_until
)
SELECT id, recipient, sender, sender_name,
  CASE kind
    WHEN 'event_tool' THEN 'event'
    WHEN 'event_turn' THEN 'event'
    WHEN 'event_next' THEN 'note'
    ELSE kind
  END,
  body, created_at, delivered_at, delivery_owner, attempts, last_error,
  position, display, payload, dropped_at,
  CASE kind
    WHEN 'webhook' THEN 'wait'
    WHEN 'event_turn' THEN 'wait'
    WHEN 'acp' THEN 'alone'
    WHEN 'event_next' THEN 'next_turn'
    WHEN 'shell' THEN 'attach'
    ELSE 'steer'
  END,
  key, held_until
FROM temp.mail_kept;
-- albedo: requires table temp.mail_remote_kept
INSERT INTO mail_remote(letter, sender, peer, host)
SELECT letter, sender, peer, host FROM temp.mail_remote_kept;
-- albedo: requires table temp.mail_stops_kept
INSERT INTO mail_stops(letter, reason, detail)
SELECT letter, reason, detail FROM temp.mail_stops_kept;
-- albedo: requires table temp.mail_kept
DROP TABLE temp.mail_kept;
-- albedo: requires table temp.mail_remote_kept
DROP TABLE temp.mail_remote_kept;
-- albedo: requires table temp.mail_stops_kept
DROP TABLE temp.mail_stops_kept;
