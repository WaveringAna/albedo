-- albedo: script
CREATE TABLE IF NOT EXISTS worktrees (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    path TEXT NOT NULL,
    workspace TEXT NOT NULL,
    repo TEXT NOT NULL,
    origin TEXT NOT NULL,
    kind TEXT NOT NULL,
    revision TEXT,
    branch TEXT,
    session TEXT,
    created_by TEXT,
    created_at INTEGER NOT NULL
  ) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS agent_worktree_caches (
  worktree TEXT PRIMARY KEY REFERENCES worktrees(id) ON DELETE CASCADE,
  device INTEGER NOT NULL,
  inode INTEGER NOT NULL
) WITHOUT ROWID;
