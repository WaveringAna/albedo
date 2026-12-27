SELECT CAST((SELECT timestamp FROM transcript WHERE session = @session AND seq >= @low ORDER BY seq LIMIT 1) AS INTEGER) AS first?,
  CAST((SELECT timestamp FROM transcript WHERE session = @session AND seq <= @high ORDER BY seq DESC LIMIT 1) AS INTEGER) AS last?;
