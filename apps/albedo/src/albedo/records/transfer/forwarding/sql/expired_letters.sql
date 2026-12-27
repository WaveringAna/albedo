SELECT id, recipient, sender, sender_name, kind, body, peer, host, direction
FROM mail_outbox
WHERE delivered_at IS NULL AND bounced_at IS NULL AND created_at < @cutoff
ORDER BY created_at LIMIT @page_size;
