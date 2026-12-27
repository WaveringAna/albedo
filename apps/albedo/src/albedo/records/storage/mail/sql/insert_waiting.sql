-- albedo: native errors
-- albedo: binds sender:TEXT?, created_at:INTEGER, at_front:INTEGER, display:TEXT?, payload:BLOB?, delivery_key:TEXT?, capacity:INTEGER
INSERT INTO mail(id, recipient, sender, sender_name, kind, body, created_at, position, display, payload, deliver, key)
SELECT @id, @recipient, @sender, @sender_name, @kind, @body, @created_at,
  CASE WHEN @at_front = 1 THEN
    COALESCE((SELECT MIN(position) FROM mail WHERE recipient=@recipient AND
-- albedo: include waiting.sql.inc
), 1) - 1
  ELSE
    COALESCE((SELECT MAX(position) FROM mail WHERE recipient=@recipient AND
-- albedo: include waiting.sql.inc
), 0) + 1
  END,
  @display, @payload, @deliver, @delivery_key
WHERE (SELECT count(*) FROM mail WHERE recipient=@recipient AND
-- albedo: include waiting.sql.inc
) < @capacity
RETURNING id AS id!
