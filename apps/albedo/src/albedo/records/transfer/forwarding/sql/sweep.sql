SELECT DISTINCT peer FROM mail_outbox WHERE direction='push' AND delivered_at IS NULL AND bounced_at IS NULL
