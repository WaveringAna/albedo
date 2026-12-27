-- returns: SessionSummaryRow
SELECT s.id AS id!, COALESCE(s.name, '') AS given!, f.name AS family?,
  s.title, s.cwd, COALESCE(s.desired_workspace, s.cwd) AS workspace!
FROM sessions s LEFT JOIN session_family f ON f.session = s.id
WHERE s.id = @key OR f.name = @key OR s.name = @key OR s.title = @key
ORDER BY s.id = @key DESC, s.activity_seq DESC, s.rowid DESC LIMIT 1;
