SELECT id AS id!, CAST(substr(body, 1, 512) AS TEXT) AS preview!, created_at
FROM mail WHERE recipient = @recipient AND sender = @sender AND kind = 'request' AND delivered_at IS NOT NULL
ORDER BY created_at DESC, id DESC LIMIT 1;
