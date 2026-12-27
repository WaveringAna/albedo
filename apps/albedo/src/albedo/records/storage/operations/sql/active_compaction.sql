SELECT id AS id! FROM operations
WHERE target=@session AND kind='compaction' AND terminal_at IS NULL LIMIT 1;
