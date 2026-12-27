SELECT CAST(EXISTS (SELECT 1 FROM input_turns WHERE id = @id AND session = @session AND state = 'running') AS INTEGER) AS allowed!;
