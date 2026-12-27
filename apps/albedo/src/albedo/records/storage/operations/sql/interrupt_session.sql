UPDATE sessions SET stage='interrupted'
WHERE id=@session AND EXISTS(SELECT 1 FROM operations
WHERE target=@session AND kind='compaction' AND terminal_at IS NULL);
