SELECT id AS id! FROM mail WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc

  AND id IN (SELECT value FROM json_each(CAST(@ids AS TEXT)));
