-- albedo: script
CREATE TEMP TABLE mail_remote_kept AS
SELECT letter, sender, peer, host FROM mail_remote;
CREATE TEMP TABLE mail_stops_kept AS
SELECT letter, reason, detail FROM mail_stops;
CREATE TEMP TABLE mail_kept AS
SELECT id, recipient, sender, sender_name, kind, body, created_at, delivered_at,
  delivery_owner, attempts, last_error, position, display, payload, dropped_at,
  key, held_until
FROM mail;
DROP TABLE mail;
