WITH positions AS (
  SELECT id, ROW_NUMBER() OVER (PARTITION BY recipient ORDER BY created_at, id) AS position
  FROM mail WHERE
-- albedo: include waiting.sql.inc

)
UPDATE mail SET position = positions.position FROM positions WHERE mail.id = positions.id;
