UPDATE mail SET attempts = attempts + 1, last_error = @reason WHERE id = @id AND
-- albedo: include waiting.sql.inc
;
