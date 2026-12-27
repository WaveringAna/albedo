-- returns: OriginSessionRow
-- albedo: binds origins:TEXT
-- albedo: columns id:TEXT, origin:TEXT
WITH places AS MATERIALIZED (
  SELECT
    d.cwd AS cwd,
    COALESCE(
      (SELECT w.origin FROM worktrees w
       WHERE d.cwd = w.workspace OR d.cwd = w.path OR instr(d.cwd, w.path || '/') = 1
       LIMIT 1),
      d.cwd
    ) AS origin
  FROM (SELECT DISTINCT cwd FROM sessions WHERE stage <> 'importing') d
)
SELECT s.id AS id, p.origin AS origin
FROM sessions s
JOIN places p ON p.cwd = s.cwd
WHERE s.stage <> 'importing'
  AND p.origin IN (SELECT value FROM json_each(CAST(@origins AS TEXT)))
ORDER BY s.activity_seq DESC, s.rowid DESC;
