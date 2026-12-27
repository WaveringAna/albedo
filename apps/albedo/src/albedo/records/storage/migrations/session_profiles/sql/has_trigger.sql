SELECT CAST(COUNT(*) AS INTEGER) AS count!
FROM sqlite_master WHERE type = 'trigger' AND name = 'transcript_profile_insert';
