import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo/workspace/worktree/sql/cache_candidates.sql
pub type CacheRow {
  CacheRow(
    id: String,
    path: String,
    repo: String,
    name: String,
    session: String,
    device: Int,
    inode: Int,
  )
}

/// Shared return type for queries in this directory:
///   src/albedo/workspace/worktree/sql/all_recorded.sql
///   src/albedo/workspace/worktree/sql/by_repo_and_name.sql
///   src/albedo/workspace/worktree/sql/find_with_repo.sql
///   src/albedo/workspace/worktree/sql/find_without_repo.sql
///   src/albedo/workspace/worktree/sql/for_repo.sql
///   src/albedo/workspace/worktree/sql/for_session.sql
///   src/albedo/workspace/worktree/sql/for_sessions.sql
///   src/albedo/workspace/worktree/sql/for_workspace.sql
pub type WorktreeRow {
  WorktreeRow(
    id: String,
    name: String,
    path: String,
    workspace: String,
    repo: String,
    origin: String,
    kind: String,
    revision: Option(String),
    branch: Option(String),
    session: Option(String),
  )
}

fn cache_row_decoder() -> decode.Decoder(CacheRow) {
  use id <- decode.field(0, decode.string)
  use path <- decode.field(1, decode.string)
  use repo <- decode.field(2, decode.string)
  use name <- decode.field(3, decode.string)
  use session <- decode.field(4, decode.string)
  use device <- decode.field(5, decode.int)
  use inode <- decode.field(6, decode.int)
  decode.success(CacheRow(id:, path:, repo:, name:, session:, device:, inode:))
}

fn worktree_row_decoder() -> decode.Decoder(WorktreeRow) {
  use id <- decode.field(0, decode.string)
  use name <- decode.field(1, decode.string)
  use path <- decode.field(2, decode.string)
  use workspace <- decode.field(3, decode.string)
  use repo <- decode.field(4, decode.string)
  use origin <- decode.field(5, decode.string)
  use kind <- decode.field(6, decode.string)
  use revision <- decode.field(7, decode.optional(decode.string))
  use branch <- decode.field(8, decode.optional(decode.string))
  use session <- decode.field(9, decode.optional(decode.string))
  decode.success(WorktreeRow(
    id:,
    name:,
    path:,
    workspace:,
    repo:,
    origin:,
    kind:,
    revision:,
    branch:,
    session:,
  ))
}

/// Generated from src/albedo/workspace/worktree/sql/all_recorded.sql
pub fn all_recorded(
  db db: sqlight.Connection,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees ORDER BY created_at DESC, name ASC",
    on: db,
    with: [],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/attach_session.sql
pub fn attach_session(
  db db: sqlight.Connection,
  session session: Option(String),
  id id: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("UPDATE worktrees SET session=? WHERE id=?", on: db, with: [
    sqlight.nullable(sqlight.text, session),
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/workspace/worktree/sql/by_repo_and_name.sql
pub fn by_repo_and_name(
  db db: sqlight.Connection,
  repo repo: String,
  name name: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE repo=@repo AND name=@name LIMIT 1",
    on: db,
    with: [sqlight.text(repo), sqlight.text(name)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/cache_candidates.sql
pub fn cache_candidates(
  db db: sqlight.Connection,
  target target: String,
  cutoff cutoff: Int,
) -> Result(List(CacheRow), String) {
  albedo_sqlite.rows(
    "SELECT w.id AS id, w.path, w.repo, w.name, w.session AS session, a.device, a.inode FROM agent_worktree_caches a JOIN worktrees w ON w.id=a.worktree JOIN sessions s ON s.id=w.session LEFT JOIN session_family f ON f.session=s.id WHERE w.kind='git' AND (w.id=@target OR @target='') AND COALESCE(f.closed_at,s.peer_closed_at) BETWEEN 1 AND @cutoff AND NOT EXISTS ( SELECT 1 FROM sessions other WHERE other.id<>s.id AND ( other.cwd=w.path OR instr(other.cwd,w.path || '/')=1 OR other.desired_workspace=w.path OR instr(other.desired_workspace,w.path || '/')=1 ) ) ORDER BY COALESCE(f.closed_at,s.peer_closed_at), w.id",
    on: db,
    with: [sqlight.text(target), sqlight.int(cutoff)],
    expecting: cache_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/clear_agent.sql
pub fn clear_agent(
  db db: sqlight.Connection,
  worktree worktree: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM agent_worktree_caches WHERE worktree=@worktree",
    on: db,
    with: [sqlight.text(worktree)],
  )
}

/// Generated from src/albedo/workspace/worktree/sql/create_worktrees.sql
pub fn create_worktrees(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo/workspace/worktree/sql/create_worktrees.sql",
      "CREATE TABLE IF NOT EXISTS worktrees (\n    id TEXT PRIMARY KEY,\n    name TEXT NOT NULL,\n    path TEXT NOT NULL,\n    workspace TEXT NOT NULL,\n    repo TEXT NOT NULL,\n    origin TEXT NOT NULL,\n    kind TEXT NOT NULL,\n    revision TEXT,\n    branch TEXT,\n    session TEXT,\n    created_by TEXT,\n    created_at INTEGER NOT NULL\n  ) WITHOUT ROWID;\nCREATE TABLE IF NOT EXISTS agent_worktree_caches (\n  worktree TEXT PRIMARY KEY REFERENCES worktrees(id) ON DELETE CASCADE,\n  device INTEGER NOT NULL,\n  inode INTEGER NOT NULL\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo/workspace/worktree/sql/find_with_repo.sql
pub fn find_with_repo(
  db db: sqlight.Connection,
  key key: String,
  path path: String,
  repo repo: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE id=@key OR path=@path OR workspace=@path OR (name=@key AND repo=@repo) ORDER BY id=@key DESC, repo=@repo DESC LIMIT 1",
    on: db,
    with: [sqlight.text(key), sqlight.text(path), sqlight.text(repo)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/find_without_repo.sql
pub fn find_without_repo(
  db db: sqlight.Connection,
  key key: String,
  path path: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE id=@key OR path=@path OR workspace=@path OR name=@key ORDER BY id=@key DESC, repo=NULL DESC LIMIT 1",
    on: db,
    with: [sqlight.text(key), sqlight.text(path)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/for_repo.sql
pub fn for_repo(
  db db: sqlight.Connection,
  repo repo: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE repo=@repo ORDER BY created_at DESC, name ASC",
    on: db,
    with: [sqlight.text(repo)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/for_session.sql
pub fn for_session(
  db db: sqlight.Connection,
  session session: String,
  path path: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE session=@session OR workspace=@path OR path=@path OR instr(@path, path || '/') = 1 ORDER BY session=@session DESC LIMIT 1",
    on: db,
    with: [sqlight.text(session), sqlight.text(path)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/for_sessions.sql
pub fn for_sessions(
  db db: sqlight.Connection,
  sessions sessions: String,
  paths paths: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE session IN (SELECT value FROM json_each(CAST(@sessions AS TEXT))) OR workspace IN (SELECT value FROM json_each(CAST(@paths AS TEXT))) OR path IN (SELECT value FROM json_each(CAST(@paths AS TEXT))) OR ( path <> '' AND EXISTS ( SELECT 1 FROM json_each(CAST(@paths AS TEXT)) AS p WHERE instr(p.value, worktrees.path || '/') = 1 ) )",
    on: db,
    with: [sqlight.text(sessions), sqlight.text(paths)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/for_workspace.sql
pub fn for_workspace(
  db db: sqlight.Connection,
  path path: String,
) -> Result(List(WorktreeRow), String) {
  albedo_sqlite.rows(
    "SELECT id AS id, name, path, workspace, repo, origin, kind, revision, branch, session FROM worktrees WHERE workspace=@path OR path=@path OR instr(@path, path || '/') = 1 LIMIT 1",
    on: db,
    with: [sqlight.text(path)],
    expecting: worktree_row_decoder(),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/forget_session.sql
pub fn forget_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE worktrees SET session=NULL WHERE session=?",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo/workspace/worktree/sql/made_from_in.sql
pub fn made_from_in(
  db db: sqlight.Connection,
  origin origin: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT workspace FROM worktrees WHERE origin=?1 ORDER BY created_at, id",
    on: db,
    with: [sqlight.text(origin)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/mark_agent.sql
pub fn mark_agent(
  db db: sqlight.Connection,
  worktree worktree: String,
  device device: Int,
  inode inode: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO agent_worktree_caches(worktree,device,inode) VALUES(@worktree,@device,@inode)",
    on: db,
    with: [sqlight.text(worktree), sqlight.int(device), sqlight.int(inode)],
  )
}

/// Generated from src/albedo/workspace/worktree/sql/origin_in.sql
pub fn origin_in(
  db db: sqlight.Connection,
  workspace workspace: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT origin FROM worktrees WHERE workspace=?1 OR path=?1 OR instr(?1, path || '/') = 1 LIMIT 1",
    on: db,
    with: [sqlight.text(workspace)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo/workspace/worktree/sql/record.sql
pub fn record(
  db db: sqlight.Connection,
  id id: String,
  name name: String,
  path path: String,
  workspace workspace: String,
  repo repo: String,
  origin origin: String,
  kind kind: String,
  revision revision: Option(String),
  branch branch: Option(String),
  session session: Option(String),
  created_by created_by: Option(String),
  created_at created_at: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO worktrees(id,name,path,workspace,repo,origin,kind,revision,branch,session,created_by,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET path=excluded.path, workspace=excluded.workspace, origin=excluded.origin, kind=excluded.kind, revision=COALESCE(excluded.revision,worktrees.revision), branch=COALESCE(excluded.branch,worktrees.branch), session=COALESCE(excluded.session,worktrees.session)",
    on: db,
    with: [
      sqlight.text(id),
      sqlight.text(name),
      sqlight.text(path),
      sqlight.text(workspace),
      sqlight.text(repo),
      sqlight.text(origin),
      sqlight.text(kind),
      sqlight.nullable(sqlight.text, revision),
      sqlight.nullable(sqlight.text, branch),
      sqlight.nullable(sqlight.text, session),
      sqlight.nullable(sqlight.text, created_by),
      sqlight.int(created_at),
    ],
  )
}

/// Generated from src/albedo/workspace/worktree/sql/remove.sql
pub fn remove(db db: sqlight.Connection, id id: String) -> Result(Nil, String) {
  albedo_sqlite.run("DELETE FROM worktrees WHERE id=?", on: db, with: [
    sqlight.text(id),
  ])
}

/// Generated from src/albedo/workspace/worktree/sql/sessions_in.sql
pub fn sessions_in(
  db db: sqlight.Connection,
  cwd cwd: String,
  cwd_2 cwd_2: String,
  param param: String,
  desired_workspace desired_workspace: Option(String),
  desired_workspace_2 desired_workspace_2: Option(String),
  param_2 param_2: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT id AS id FROM sessions WHERE cwd=? OR cwd=? OR instr(cwd, ?) = 1 OR desired_workspace=? OR desired_workspace=? OR instr(desired_workspace, ?) = 1",
    on: db,
    with: [
      sqlight.text(cwd),
      sqlight.text(cwd_2),
      sqlight.text(param),
      sqlight.nullable(sqlight.text, desired_workspace),
      sqlight.nullable(sqlight.text, desired_workspace_2),
      sqlight.text(param_2),
    ],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
