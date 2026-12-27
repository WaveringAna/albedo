-- albedo: fragment
AND (
  (
    instr(s.cwd, ?) = 1
    AND instr(trim(substr(s.cwd, length(?) + 1), '/'), '/') > 0
  )
  OR EXISTS (
    SELECT 1 FROM worktrees
    WHERE workspace = s.cwd OR path = s.cwd OR instr(s.cwd, path || '/') = 1
  )
) = ?
