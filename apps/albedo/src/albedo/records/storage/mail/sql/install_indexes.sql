-- albedo: script
DROP INDEX IF EXISTS mail_pending;
CREATE INDEX IF NOT EXISTS mail_waiting ON mail(recipient,position) WHERE
-- albedo: include waiting.sql.inc
;
CREATE INDEX IF NOT EXISTS mail_conversation ON mail(recipient,sender,created_at);
CREATE INDEX IF NOT EXISTS mail_outgoing ON mail(sender,recipient,created_at);
CREATE INDEX IF NOT EXISTS mail_key ON mail(recipient,key) WHERE key IS NOT NULL;
CREATE INDEX IF NOT EXISTS mail_key_undelivered ON mail(key,id) WHERE key IS NOT NULL AND delivered_at IS NULL;
CREATE INDEX IF NOT EXISTS mail_key_delivered ON mail(key,id) WHERE key IS NOT NULL AND delivered_at IS NOT NULL;
