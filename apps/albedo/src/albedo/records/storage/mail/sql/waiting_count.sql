SELECT CAST(count(*) AS INTEGER) AS count! FROM mail WHERE recipient = @recipient AND
-- albedo: include waiting.sql.inc
;
