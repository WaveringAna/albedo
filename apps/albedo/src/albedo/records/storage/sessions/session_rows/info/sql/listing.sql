-- returns: InfoRow
SELECT
-- albedo: include info_columns.sql.inc
COALESCE((SELECT name FROM session_family WHERE session = sessions.id), '') AS family_name!
FROM sessions
WHERE 1 /* albedo: predicates */ AND stage != @importing AND (@workspace = '' OR cwd = @workspace)
ORDER BY activity_seq DESC, rowid DESC;
