-- returns: InfoRow
SELECT
-- albedo: include info_columns.sql.inc
'' AS family_name!
FROM sessions WHERE stage!=@importing ORDER BY activity_seq DESC,rowid DESC
