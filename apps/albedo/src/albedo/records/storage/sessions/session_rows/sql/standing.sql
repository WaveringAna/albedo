SELECT CAST(stage = 'importing' AS INTEGER) AS importing!,
  CAST(moved IS NOT NULL AS INTEGER) AS moved!
FROM sessions WHERE id = @session;
