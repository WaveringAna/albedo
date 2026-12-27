SELECT CAST(COALESCE(MAX(id), 0) AS INTEGER) AS revision!
FROM transcript_rewrites WHERE session = @session AND seq < @cut;
