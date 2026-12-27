SELECT id AS id! FROM mail
WHERE kind = 'event' AND created_at >= @since
  AND recipient IN (SELECT value FROM json_each(@sessions_json));
