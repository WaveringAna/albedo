-- returns: CacheRow
SELECT w.id AS id!, w.path, w.repo, w.name, w.session AS session!, a.device, a.inode
FROM agent_worktree_caches a
JOIN worktrees w ON w.id=a.worktree
JOIN sessions s ON s.id=w.session
LEFT JOIN session_family f ON f.session=s.id
WHERE w.kind='git' AND (w.id=@target OR @target='')
  AND COALESCE(f.closed_at,s.peer_closed_at) BETWEEN 1 AND @cutoff
  AND NOT EXISTS (
    SELECT 1 FROM sessions other
    WHERE other.id<>s.id AND (
      other.cwd=w.path OR instr(other.cwd,w.path || '/')=1
      OR other.desired_workspace=w.path OR instr(other.desired_workspace,w.path || '/')=1
    )
  )
ORDER BY COALESCE(f.closed_at,s.peer_closed_at), w.id
