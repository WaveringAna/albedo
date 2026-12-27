UPDATE mail SET held_until = @until WHERE id = @id AND recipient = @recipient AND
-- albedo: include waiting.sql.inc
;
