SELECT cwd AS active!, desired_workspace AS desired!, workspace_revision AS revision! FROM sessions WHERE id=? AND desired_workspace IS NOT NULL
