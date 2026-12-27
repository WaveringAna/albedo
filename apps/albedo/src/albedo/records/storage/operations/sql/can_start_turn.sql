SELECT CAST(EXISTS (SELECT 1 FROM input_turns WHERE id = @id AND session = @session AND state = 'running') OR (
  NOT EXISTS (SELECT 1 FROM input_turns WHERE id = @id)
  AND EXISTS (SELECT 1 FROM sessions
    WHERE id = @session AND deletion_id IS NULL AND desired_workspace IS NULL AND cwd = @workspace)
) AS INTEGER) AS allowed!;
