-- returns: InfoRow
SELECT
-- albedo: include info_columns.sql.inc
'' AS family_name!
FROM sessions WHERE id = @id AND stage != @importing;
