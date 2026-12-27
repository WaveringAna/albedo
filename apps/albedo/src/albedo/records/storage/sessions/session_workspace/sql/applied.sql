UPDATE sessions SET cwd=desired_workspace,desired_workspace=NULL WHERE id=? AND workspace_revision=? AND desired_workspace=? RETURNING id AS id!
