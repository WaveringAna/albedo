//// Work items filed under the moved workspace.

import albedo_ext_work/generated/sql/transfer_sql
import albedo_sdk/transfer.{RowId, Shift, Table}

/// Ids are renumbered on the target; a parent keeps pointing at its item.
pub fn adapter() -> transfer.Adapter {
  transfer.Adapter(
    ..transfer.declare(
      "work",
      [
        Table("work", 1, transfer_sql.workspace_scope),
        Table("work_sessions", 1, transfer_sql.work_sessions_scope),
      ],
      [],
    ),
    shifts: [
      Shift("work", "id", RowId("work")),
      Shift("work", "parent", RowId("work")),
      Shift("work_sessions", "work_id", RowId("work")),
    ],
    workspaces: [#("work", "cwd")],
  )
}
