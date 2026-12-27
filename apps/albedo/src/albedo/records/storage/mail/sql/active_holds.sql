SELECT id AS id!, held_until AS held_until! FROM mail
WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc
AND kind != 'event' AND held_until > @now;
