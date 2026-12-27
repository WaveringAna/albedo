UPDATE mail SET position = @position WHERE id = @id AND recipient = @recipient AND
-- albedo: include waiting.sql.inc
;
