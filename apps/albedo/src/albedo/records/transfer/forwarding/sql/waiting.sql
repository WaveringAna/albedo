SELECT id,recipient,sender,sender_name,kind,body FROM mail_outbox WHERE direction=? AND peer=? AND delivered_at IS NULL AND bounced_at IS NULL ORDER BY created_at,id LIMIT ?
