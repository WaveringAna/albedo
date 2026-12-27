SELECT id AS id! FROM mail WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc

ORDER BY position, created_at, id;
