UPDATE mail SET dropped_at = @now, payload = NULL WHERE recipient = @recipient AND key = @key AND
-- albedo: include waiting.sql.inc
;
