UPDATE mail SET body = @body, display = @display, payload = @payload, held_until = NULL
WHERE id = @id AND recipient = @recipient AND kind = 'chat' AND
-- albedo: include waiting.sql.inc
RETURNING id AS id!;
