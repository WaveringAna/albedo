SELECT CAST(1 AS INTEGER) AS present FROM sessions WHERE cwd = @workspace OR desired_workspace = @workspace LIMIT 1;
