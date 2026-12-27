UPDATE sessions SET desired_workspace = @destination, workspace_move_id = @move_id, workspace_revision = workspace_revision + 1, config_revision = config_revision + 1
-- albedo: include workspace_membership.sql.inc
