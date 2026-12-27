-- albedo: binds importing:TEXT
SELECT s.cwd AS location!, CAST(COUNT(*) AS INTEGER) AS use_count!,
  CAST(MAX(s.last_assistant_at) AS INTEGER) AS activity_at?
FROM sessions s WHERE 1 /* albedo: predicates */ AND s.stage != @importing
GROUP BY s.cwd ORDER BY s.cwd;
