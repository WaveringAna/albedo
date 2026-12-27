-- returns: CwdCountRow
-- albedo: binds workspaces:TEXT
SELECT cwd AS cwd!, CAST(COUNT(*) AS INTEGER) AS count!
FROM sessions
WHERE stage <> 'importing'
  AND cwd IN (SELECT value FROM json_each(CAST(@workspaces AS TEXT)))
GROUP BY cwd;
