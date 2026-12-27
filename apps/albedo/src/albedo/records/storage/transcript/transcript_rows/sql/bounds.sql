SELECT CAST((SELECT COALESCE(MIN(seq), 1) FROM transcript WHERE session = @session) AS INTEGER) AS low!,
  CAST((SELECT COALESCE(MAX(seq), 0) FROM transcript WHERE session = @session) AS INTEGER) AS high!;
