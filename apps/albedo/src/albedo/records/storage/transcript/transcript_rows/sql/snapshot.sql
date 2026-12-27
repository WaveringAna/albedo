SELECT CAST(COALESCE((SELECT MAX(seq) FROM transcript WHERE session = @session), 0) AS INTEGER) AS upper!,
  CAST(COALESCE((SELECT MAX(rowid) FROM continuation_markers WHERE session = @session), 0) AS INTEGER) AS continuation_upper!;
