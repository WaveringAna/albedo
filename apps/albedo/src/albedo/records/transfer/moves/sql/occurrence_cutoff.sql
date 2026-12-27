SELECT COALESCE(since, created_at, 0) AS cutoff! FROM moves WHERE id = @id;
