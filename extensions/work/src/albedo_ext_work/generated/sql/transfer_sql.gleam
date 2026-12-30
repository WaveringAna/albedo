/// Generated from src/albedo_ext_work/transfer/sql/work_sessions_scope.sql
pub const work_sessions_scope =
  "work_id IN (SELECT id FROM work WHERE cwd IN (SELECT path FROM transfer_workspace))"

/// Generated from src/albedo_ext_work/transfer/sql/workspace_scope.sql
pub const workspace_scope = "cwd IN (SELECT path FROM transfer_workspace)"
