UPDATE mail_outbox SET bounced_at=?,last_error=? WHERE id=? AND bounced_at IS NULL AND delivered_at IS NULL RETURNING host
