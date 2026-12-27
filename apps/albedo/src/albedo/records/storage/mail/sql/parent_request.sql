SELECT id AS id!, CAST(substr(body, 1, 512) AS TEXT) AS preview!
FROM mail
WHERE recipient = @recipient AND sender = @parent AND kind IN ('task', 'request', 'message')
  AND delivered_at IS NOT NULL
ORDER BY created_at DESC, id DESC LIMIT 1;
