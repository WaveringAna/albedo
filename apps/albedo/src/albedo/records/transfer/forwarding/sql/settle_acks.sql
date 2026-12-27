UPDATE mail_outbox SET delivered_at=?,last_error=NULL WHERE id=? AND peer=? AND delivered_at IS NULL
