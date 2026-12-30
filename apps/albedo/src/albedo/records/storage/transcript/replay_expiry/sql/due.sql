-- albedo: binds cutoff:INTEGER
SELECT s.id AS session!, COALESCE(e.through, 0) AS through! FROM sessions s
LEFT JOIN replay_expiry e ON e.session = s.id
WHERE COALESCE(e.pending_from, 0) <= @cutoff
  AND s.stage <> 'importing' AND s.deletion_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM session_family f WHERE f.session = s.id AND f.handoff_pending = 1)
ORDER BY COALESCE(e.pending_from, 0);
