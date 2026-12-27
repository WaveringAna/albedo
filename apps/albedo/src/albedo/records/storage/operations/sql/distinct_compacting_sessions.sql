SELECT DISTINCT target AS target! FROM operations
WHERE kind='compaction' AND terminal_at IS NULL;
