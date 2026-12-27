UPDATE mail SET delivered_at = @now, payload = NULL, held_until = NULL
WHERE id = @id AND recipient = @recipient AND
-- albedo: include waiting.sql.inc
RETURNING id AS id!;
