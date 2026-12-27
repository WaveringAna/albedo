SELECT id AS id! FROM sessions WHERE workspace_move_id=? AND desired_workspace IS NULL AND cwd=? ORDER BY id LIMIT 200
