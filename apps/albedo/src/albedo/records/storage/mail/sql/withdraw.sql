UPDATE mail SET dropped_at = @now WHERE recipient = @recipient
AND (id = @key OR key = @key) AND payload IS NULL AND
-- albedo: include waiting.sql.inc
RETURNING id AS id!;
